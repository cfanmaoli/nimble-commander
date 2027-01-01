// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ShellTask.h"
#include "Log.h"
#include <Base/CommonPaths.h>
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <Base/mach_time.h>
#include <Base/spinlock.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Utility/PathManip.h>
#include <Utility/SystemInformation.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <dirent.h>
#include <fcntl.h>
#include <fmt/format.h>
#include <fmt/std.h>
#include <iostream>
#include <libproc.h>
#include <memory_resource>
#include <mutex>
#include <optional>
#include <queue>
#include <sys/ioctl.h>
#include <sys/proc_info.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <vector>

namespace nc::term {

static const int g_PromptPipe = 20;
static const int g_SemaphorePipe = 21;
static std::atomic<uint64_t> g_TCSHPipeGeneration{0};

static char *g_BashParams[3] = {const_cast<char *>("bash"), const_cast<char *>("--login"), nullptr};
static char *g_ZSHParams[3] = {const_cast<char *>("-Z"), const_cast<char *>("-g"), nullptr};
static char *g_TCSH[2] = {const_cast<char *>("tcsh"), nullptr};
static char **g_ShellParams[3] = {g_BashParams, g_ZSHParams, g_TCSH};

static const char *g_ZSHHistControlCmd = "setopt HIST_IGNORE_SPACE\n";

static bool IsDirectoryAvailableForBrowsing(const char *_path) noexcept;
static bool IsDirectoryAvailableForBrowsing(const std::string &_path) noexcept;
static std::string GetDefaultShell();
static bool WaitUntilBecomes(int _pid,
                             std::string_view _expected_image_path,
                             std::chrono::nanoseconds _timeout,
                             std::chrono::nanoseconds _pull_period) noexcept;
static ShellTask::ShellType DetectShellType(std::string_view _path) noexcept;
static bool fd_is_valid(int fd);
static void KillAndReap(int _pid, std::chrono::nanoseconds _gentle_deadline, std::chrono::nanoseconds _brutal_deadline);
static void TurnOffSigPipe();
static bool IsProcessDead(int _pid) noexcept;
static std::optional<std::filesystem::path> TryToResolve(const std::filesystem::path &_path);

static bool IsDirectoryAvailableForBrowsing(const char *_path) noexcept
{
    DIR *dirp = opendir(_path);
    if( dirp == nullptr )
        return false;
    closedir(dirp);
    return true;
}

static bool IsDirectoryAvailableForBrowsing(const std::string &_path) noexcept
{
    return IsDirectoryAvailableForBrowsing(_path.c_str());
}

static std::string GetDefaultShell()
{
    if( const char *shell = getenv("SHELL") )
        return shell;
    else // setup is very weird
        return "/bin/bash";
}

static bool IsProcessDead(int _pid) noexcept
{
    const bool dead = kill(_pid, 0) < 0;
    return dead && errno == ESRCH;
}

static bool WaitUntilBecomes(int _pid,
                             std::string_view _expected_image_path,
                             std::chrono::nanoseconds _timeout,
                             std::chrono::nanoseconds _pull_period) noexcept
{
    const auto deadline = base::machtime() + _timeout;
    while( true ) {
        if( IsProcessDead(_pid) )
            return false;

        char current_path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if( proc_pidpath(_pid, current_path, sizeof(current_path)) <= 0 )
            return false;
        if( current_path == _expected_image_path )
            return true;

        if( base::machtime() >= deadline )
            return false;
        std::this_thread::sleep_for(_pull_period);
    }
}

static ShellTask::ShellType DetectShellType(std::string_view _path) noexcept
{
    if( _path.ends_with("/bash") )
        return ShellTask::ShellType::Bash;
    if( _path.ends_with("/zsh") )
        return ShellTask::ShellType::ZSH;
    if( _path.ends_with("/tcsh") )
        return ShellTask::ShellType::TCSH;
    if( _path.ends_with("/csh") )
        return ShellTask::ShellType::TCSH;
    return ShellTask::ShellType::Unknown;
}

static bool fd_is_valid(int fd)
{
    return fcntl(fd, F_GETFD) != -1 || errno != EBADF;
}

static void TurnOffSigPipe()
{
    static std::once_flag once;
    std::call_once(once, [] { signal(SIGPIPE, SIG_IGN); });
}

static void KillAndReap(int _pid, std::chrono::nanoseconds _gentle_deadline, std::chrono::nanoseconds _brutal_deadline)
{
    constexpr auto poll_wait = std::chrono::milliseconds(1);
    // 1st attempt - do with a gentle SIGTERM
    kill(_pid, SIGTERM);
    int status = 0;
    int waitpid_rc = 0;
    const auto gentle_deadline = base::machtime() + _gentle_deadline;
    while( true ) {
        waitpid_rc = waitpid(_pid, &status, WNOHANG | WUNTRACED);

        if( waitpid_rc != 0 )
            break;

        if( base::machtime() >= gentle_deadline )
            break;

        std::this_thread::sleep_for(poll_wait);
    }

    if( waitpid_rc == 0 || (waitpid_rc > 0 && WIFSTOPPED(status)) ) {
        // 2nd attempt - bruteforce
        kill(_pid, SIGKILL);
        const auto brutal_deadline = base::machtime() + _brutal_deadline;
        while( true ) {
            waitpid_rc = waitpid(_pid, &status, WNOHANG);
            if( waitpid_rc != 0 )
                break;

            if( base::machtime() >= brutal_deadline ) {
                // at this point we give up and let the child linger in limbo/zombie state.
                // I have no idea what to do with the marvelous MacOS thing called
                // "E - The process is trying to exit". Subprocesses can fall into this state
                // with some low propability, deadlocking a blocking waitpid() forever.
                std::cerr << "Letting go a child at PID " << _pid << '\n';
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }
}

static std::optional<std::filesystem::path> TryToResolve(const std::filesystem::path &_path)
{
    std::error_code ec;
    auto resolved = std::filesystem::weakly_canonical(_path, ec);
    if( ec || resolved.empty() || resolved == _path )
        return std::nullopt;
    return resolved;
}

struct ShellTask::Impl {
    Impl();
    Impl(const Impl &) = delete;
    ~Impl();
    Impl &operator=(const Impl &) = delete;

    // The IO queue and group have the same lifetime as the Impl object itself, cleaning up doesn't discard them, only
    // destructor does.
    dispatch_queue_t io_queue = nullptr;
    dispatch_group_t io_group = nullptr;
    dispatch_group_t sources_cancel_group = nullptr;

    // accessible from any thread:
    std::mutex lock;
    dispatch_source_t master_source = nullptr;
    dispatch_source_t master_write_source = nullptr;
    dispatch_source_t cwd_source = nullptr;
    bool master_source_resumed = false; // io_queue / Launch only
    bool cwd_source_resumed = false;    // io_queue / Launch only
    std::atomic<TaskState> state{TaskState::Inactive};
    int master_fd = -1;
    std::atomic_int shell_pid{-1};
    int cwd_pipe[2] = {-1, -1};
    int semaphore_pipe[2] = {-1, -1};
    std::string tcsh_cwd_path;
    std::string tcsh_semaphore_path;

    std::atomic<bool> temporary_suppressed{
        false}; // will give no output until a next bash prompt will show the requested_cwd path
    int suppressed_mismatches = 0;
    std::string requested_cwd;
    std::string cwd;
    uint64_t prompts_seen = 0; // pwd prompts since the launch

    // accessible from main thread only (presumably)
    int term_sx = 80;
    int term_sy = 25;
    std::filesystem::path shell_path;
    std::filesystem::path shell_resolved_path; // may differ from shell_path if that's a symlink
    ShellType shell_type = ShellType::Unknown;
    std::vector<std::pair<std::string, std::string>> custom_env_vars;
    std::vector<std::string> custom_shell_args;

    static constexpr size_t kMaxPendingWriteBytes = 16uz * 1024 * 1024;
    std::mutex master_write_lock; // lock order: lock -> master_write_lock
    std::string pending_write_buf;
    bool master_write_source_resumed = false; // guarded by master_write_lock
    std::vector<char> master_read_buf;        // io_queue only, reused across master_fd drains

    // reading and writing the callbacks has to be protected with the lock
    mutable spinlock callback_lock;
    std::shared_ptr<OnPwdPrompt> on_pwd_prompt;
    std::shared_ptr<OnStateChange> on_state_changed;
    std::shared_ptr<OnChildOutput> on_child_output;

    // Serialized state-change notification delivery (guarded by `lock`, delivered unlocked in FIFO order).
    std::deque<TaskState> pending_state_notifications;
    bool delivering_state_notifications = false;
    std::thread::id delivering_state_thread{};
    std::condition_variable state_notifications_cv;

    void OnMasterSourceData();
    void OnMasterSourceCancellation();
    void OnMasterWriteSourceReady();
    void OnMasterWriteSourceCancellation();
    void OnCwdSourceData();
    void OnCwdSourceCancellation();
    void OnShellDied();
    bool WriteOrQueueStartupBytes(std::string_view _data);
    // Requires `lock` to be held; acquires `master_write_lock` in the canonical lock order (lock -> master_write_lock).
    WriteQueueResult WriteChildInputLocked(std::string_view _data, size_t &_pending_size_out, int &_errno_out);
    void DrainMasterOutput();
    void ProcessPwdPrompt(const void *_d, int _sz);
    void DoCalloutOnChildOutput(const void *_d, size_t _sz);
    void DoOnPwdPromptCallout(std::string_view _cwd, bool _changed) const;
    void SetState(TaskState _new_state);
    // Updates `state` and queues a state-change notification in exact transition order; `lock` must be held.
    bool EnqueueStateChangeLocked(TaskState _new_state);
    // Drains queued state-change notifications unlocked in strict FIFO order without concurrent delivery.
    void FlushStateNotifications();
    // Waits for any other thread's in-flight state-change delivery to complete and drains remaining notifications.
    void WaitForStateNotificationsDrained();
    // See ShellTask::IsAtIdlePrompt(); the lock must be held.
    [[nodiscard]] bool IsIdleLocked() const;
    // Writes all of _data to master_fd without blocking, retrying on EINTR. Returns the number of bytes written, or
    // nothing if another thread is writing to master_fd: it doesn't wait for it either.
    std::optional<size_t> TryWriteWithoutBlocking(std::string_view _data);
    // Invokes on_state_changed for a single dequeued state; `lock` must not be held.
    void DoOnStateChangedCallout(TaskState _new_state) const;
    void CleanUp();
    void DoCleanUp();
};

ShellTask::ShellTask() : I(std::make_unique<Impl>())
{
    SetShellPath(GetDefaultShell());
    TurnOffSigPipe();
}

std::filesystem::path ShellTask::DefaultShellPath()
{
    return GetDefaultShell();
}

ShellTask::~ShellTask()
{
    I->CleanUp();
}

ShellTask::Impl::Impl()
{
    // The I/O queue has to be serial
    io_queue = dispatch_queue_create("nc::term::ShellTask I/O", DISPATCH_QUEUE_SERIAL);
    io_group = dispatch_group_create();
    sources_cancel_group = dispatch_group_create();
}

ShellTask::Impl::~Impl()
{
    dispatch_release(sources_cancel_group);
    dispatch_release(io_group);
    dispatch_release(io_queue);
}

bool ShellTask::Launch(const std::filesystem::path &_work_dir)
{
    using namespace std::literals;

    // Dead is published before asynchronous PTY cleanup finishes. A caller reopening a terminal
    // in that interval must drain the old I/O sources before a new launch can reuse the task.
    if( I->state == TaskState::Dead )
        I->CleanUp();
    if( I->state != TaskState::Inactive )
        throw std::logic_error("ShellTask::Launch called when the object is not pristine");

    if( I->shell_type == ShellType::Unknown )
        return false;

    std::string initial_cwd = _work_dir.generic_string();
    {
        const auto lock = std::lock_guard{I->lock};
        I->cwd = initial_cwd;
    }
    Log::Info("Starting a new shell: {}", I->shell_path);
    if( I->shell_resolved_path != I->shell_path )
        Log::Info("{} -> {}", I->shell_path, I->shell_resolved_path);
    Log::Info("Initial work directory: {}", initial_cwd);

    // remember current locale and stuff
    const auto env = BuildEnv();
    Log::Debug("Environment:");
    for( auto &env_record : env )
        Log::Debug("\t{} = {}", env_record.first, env_record.second);

    // Keep all newly created descriptors local until fork() succeeds so errors and fork() < 0 unwind cleanly.
    int master_fd = -1;
    int slave_fd = -1;
    int cwd_pipe[2] = {-1, -1};
    int semaphore_pipe[2] = {-1, -1};
    std::string tcsh_cwd_path;
    std::string tcsh_semaphore_path;
    bool tcsh_cwd_fifo_created = false;
    bool tcsh_semaphore_fifo_created = false;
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
        close_fd(cwd_pipe[0]);
        close_fd(cwd_pipe[1]);
        close_fd(semaphore_pipe[0]);
        close_fd(semaphore_pipe[1]);
        if( tcsh_cwd_fifo_created && !tcsh_cwd_path.empty() )
            unlink(tcsh_cwd_path.c_str());
        if( tcsh_semaphore_fifo_created && !tcsh_semaphore_path.empty() )
            unlink(tcsh_semaphore_path.c_str());
    });

    // open a pseudo-terminal device
    const int openpt_rc = posix_openpt(O_RDWR);
    if( openpt_rc < 0 ) {
        Log::Warn("posix_openpt() returned a negative value");
        throw std::runtime_error("posix_openpt() returned a negative value");
    }
    Log::Debug("posix_openpt(O_RDWR) returned {} (master_fd)", openpt_rc);
    master_fd = openpt_rc;
    if( const int fl = fcntl(master_fd, F_GETFL); fl >= 0 )
        fcntl(master_fd, F_SETFL, fl | O_NONBLOCK);
    fcntl(master_fd, F_SETFD, FD_CLOEXEC);

    // grant access to the slave pseudo-terminal device
    const int graptpt_rc = grantpt(master_fd);
    if( graptpt_rc != 0 ) {
        Log::Warn("graptpt_rc() failed");
        throw std::runtime_error("graptpt_rc() failed");
    }

    // unlock a pseudo-terminal master/slave pair
    const int unlockpt_rc = unlockpt(master_fd);
    if( unlockpt_rc != 0 ) {
        Log::Warn("unlockpt() failed");
        throw std::runtime_error("unlockpt() failed");
    }

    // get name of the slave pseudo-terminal device
    const char *const ptsname = ::ptsname(master_fd);
    if( ptsname == nullptr ) {
        Log::Warn("ptsname() failed");
        throw std::runtime_error("ptsname() failed");
    }
    Log::Debug("ptsname: {}", ptsname);

    // opening a slave fd for the pseudo-terminal
    slave_fd = open(ptsname, O_RDWR);
    if( slave_fd < 0 ) {
        Log::Warn("open() returned a negative value");
        throw std::runtime_error("open() returned a negative value");
    }
    Log::Debug("slave_fd: {}", slave_fd);

    // init FIFO stuff for Shell's CWD
    if( I->shell_type == ShellType::Bash || I->shell_type == ShellType::ZSH ) {
        // for Bash and ZSH use a regular pipe handle
        const int cwd_pipe_rc = pipe(cwd_pipe);
        if( cwd_pipe_rc != 0 ) {
            Log::Warn("pipe(cwd_pipe) failed");
            throw std::runtime_error("pipe(cwd_pipe) failed");
        }

        const int semaphore_pipe_rc = pipe(semaphore_pipe);
        if( semaphore_pipe_rc != 0 ) {
            Log::Warn("pipe(semaphore_pipe) failed");
            throw std::runtime_error("pipe(semaphore_pipe) failed");
        }
    }
    else if( I->shell_type == ShellType::TCSH ) {
        // for TCSH use named fifo file. supporting [t]csh was a mistake :(
        const auto &dir = base::CommonPaths::AppTemporaryDirectory();
        const auto mypid = std::to_string(getpid());
        const auto gen = std::to_string(g_TCSHPipeGeneration.fetch_add(1, std::memory_order_relaxed));

        // open the cwd channel first
        tcsh_cwd_path = dir + "nimble_commander.tcsh.cwd_pipe." + mypid + "." + gen;
        Log::Debug("tcsh_cwd_path: {}", tcsh_cwd_path);

        const int cwd_fifo_rc = mkfifo(tcsh_cwd_path.c_str(), 0600);
        if( cwd_fifo_rc != 0 ) {
            Log::Warn("mkfifo(tcsh_cwd_path.c_str(), 0600) failed");
            throw std::runtime_error("mkfifo(tcsh_cwd_path.c_str(), 0600) failed");
        }
        tcsh_cwd_fifo_created = true;

        const int cwd_open_rc = open(tcsh_cwd_path.c_str(), O_RDWR);
        if( cwd_open_rc < 0 ) {
            Log::Warn("open(tcsh_cwd_path.c_str(), O_RDWR) failed");
            throw std::runtime_error("open(tcsh_cwd_path.c_str(), O_RDWR) failed");
        }
        cwd_pipe[0] = cwd_open_rc;

        // and then open the semaphore channel
        tcsh_semaphore_path = dir + "nimble_commander.tcsh.semaphore_pipe." + mypid + "." + gen;
        Log::Debug("tcsh_semaphore_path: {}", tcsh_semaphore_path);

        const int semaphore_fifo_rc = mkfifo(tcsh_semaphore_path.c_str(), 0600);
        if( semaphore_fifo_rc != 0 ) {
            Log::Warn("mkfifo(tcsh_semaphore_path.c_str(), 0600) failed");
            throw std::runtime_error("mkfifo(tcsh_semaphore_path.c_str(), 0600) failed");
        }
        tcsh_semaphore_fifo_created = true;

        const int semaphore_open_rc = open(tcsh_semaphore_path.c_str(), O_RDWR);
        if( semaphore_open_rc < 0 ) {
            Log::Warn("open(tcsh_semaphore_path.c_str(), O_RDWR) failed");
            throw std::runtime_error("open(tcsh_semaphore_path.c_str(), O_RDWR) failed");
        }

        semaphore_pipe[1] = semaphore_open_rc;
    }

    Log::Debug("cwd_pipe: {}, {}", cwd_pipe[0], cwd_pipe[1]);
    Log::Debug("semaphore_pipe: {}, {}", semaphore_pipe[0], semaphore_pipe[1]);

    // Pre-build child argv, envp, paths, and FD-list buffer before fork() so the child does no
    // heap allocation, libc locking, or C++ runtime calls between fork() and execve().
    const char *const work_dir_cstr = initial_cwd.c_str();
    const char *const shell_path_cstr = I->shell_resolved_path.c_str();
    unsigned short child_term_sx = 0;
    unsigned short child_term_sy = 0;
    {
        const auto lock = std::lock_guard{I->lock};
        child_term_sx = static_cast<unsigned short>(I->term_sx);
        child_term_sy = static_cast<unsigned short>(I->term_sy);
    }
    const int child_cwd_write_fd = cwd_pipe[1];
    const int child_sema_read_fd = semaphore_pipe[0];
    const bool child_remap_pipes = I->shell_type != ShellType::TCSH;

    std::vector<char *> custom_argv_storage;
    char *const *shell_argv = g_ShellParams[static_cast<int>(I->shell_type)];
    if( !I->custom_shell_args.empty() ) {
        custom_argv_storage.reserve(I->custom_shell_args.size() + 1);
        for( const auto &arg : I->custom_shell_args )
            custom_argv_storage.push_back(const_cast<char *>(arg.c_str()));
        custom_argv_storage.push_back(nullptr);
        shell_argv = custom_argv_storage.data();
    }

    auto child_env_entries = BuildChildEnvEntries(env, I->custom_env_vars, I->shell_type == ShellType::Bash);
    std::vector<char *> child_envp;
    child_envp.reserve(child_env_entries.size() + 1);
    for( auto &entry : child_env_entries )
        child_envp.push_back(entry.data());
    child_envp.push_back(nullptr);

    const long raw_max_fd = sysconf(_SC_OPEN_MAX);
    const long fallback_max_fd = raw_max_fd > 0 ? raw_max_fd : 1024;
    const int fd_list_bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nullptr, 0);
    const size_t fd_buf_count =
        fd_list_bytes > 0 ? (static_cast<size_t>(fd_list_bytes) / sizeof(proc_fdinfo)) + 64 : 256;
    std::vector<proc_fdinfo> child_fd_buf(fd_buf_count);

    // Create the child process
    const auto fork_rc = fork();
    if( fork_rc < 0 ) {
        // error
        std::cerr << "fork() failed with " << errno << "!" << '\n';
        return false;
    }
    else if( fork_rc > 0 ) {
        Log::Debug("fork() returned {}", fork_rc);

        // master - commit ownership of parent-side descriptors only after fork() succeeds.
        committed = true;
        {
            const auto lock = std::lock_guard{I->lock};
            I->master_fd = master_fd;
            I->cwd_pipe[0] = cwd_pipe[0];
            I->cwd_pipe[1] = -1;
            I->semaphore_pipe[0] = -1;
            I->semaphore_pipe[1] = semaphore_pipe[1];
            I->tcsh_cwd_path = std::move(tcsh_cwd_path);
            I->tcsh_semaphore_path = std::move(tcsh_semaphore_path);
            I->shell_pid = fork_rc;
            I->temporary_suppressed.store(true, std::memory_order_release); /// HACKY!!!
        }
        close_fd(slave_fd);
        close_fd(cwd_pipe[1]);
        close_fd(semaphore_pipe[0]);

        // wait until either the forked process becomes an expected shell or dies
        const bool became_shell = WaitUntilBecomes(I->shell_pid, I->shell_resolved_path.native(), 5s, 1ms);
        if( !became_shell ) {
            Log::Warn("forked process failed to become a shell!");
            I->CleanUp(); // Well, RIP
            return false;
        }

        if( !fd_is_valid(I->master_fd) ) {
            Log::Warn("m_MasterFD is dead!");
            I->CleanUp(); // Well, RIP
            return false;
        }

        // Create all libdispatch sources suspended first; track cancel handlers so FDs are never
        // closed before GCD finishes deregistering kqueue filters.
        I->master_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, I->master_fd, 0, I->io_queue);
        dispatch_group_enter(I->sources_cancel_group);
        dispatch_source_set_event_handler_f(
            I->master_source, +[](void *_ctx) { static_cast<Impl *>(_ctx)->OnMasterSourceData(); });
        dispatch_source_set_cancel_handler_f(
            I->master_source, +[](void *_ctx) { static_cast<Impl *>(_ctx)->OnMasterSourceCancellation(); });
        dispatch_set_context(I->master_source, I.get());
        I->master_source_resumed = false;

        I->master_write_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, I->master_fd, 0, I->io_queue);
        dispatch_group_enter(I->sources_cancel_group);
        dispatch_source_set_event_handler_f(
            I->master_write_source, +[](void *_ctx) { static_cast<Impl *>(_ctx)->OnMasterWriteSourceReady(); });
        dispatch_source_set_cancel_handler_f(
            I->master_write_source, +[](void *_ctx) { static_cast<Impl *>(_ctx)->OnMasterWriteSourceCancellation(); });
        dispatch_set_context(I->master_write_source, I.get());
        I->master_write_source_resumed = false; // starts suspended until pending_write_buf is non-empty

        I->cwd_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, I->cwd_pipe[0], 0, I->io_queue);
        dispatch_group_enter(I->sources_cancel_group);
        dispatch_source_set_event_handler_f(
            I->cwd_source, +[](void *_ctx) { static_cast<Impl *>(_ctx)->OnCwdSourceData(); });
        dispatch_source_set_cancel_handler_f(
            I->cwd_source, +[](void *_ctx) { static_cast<Impl *>(_ctx)->OnCwdSourceCancellation(); });
        dispatch_set_context(I->cwd_source, I.get());
        I->cwd_source_resumed = false;

        if( I->shell_type == ShellType::ZSH ) {
            // say ZSH to not put into history any commands starting with space character
            if( !I->WriteOrQueueStartupBytes(g_ZSHHistControlCmd) ) {
                Log::Warn("failed to write histctrl cmd, errno: {} ({})", errno, strerror(errno));
                I->CleanUp(); // Well, RIP
                return false;
            }
        }

        // write prompt setup to the shell
        const std::string prompt_setup = ComposePromptCommand();
        Log::Debug("prompt_setup: {}", prompt_setup);
        if( !I->WriteOrQueueStartupBytes(prompt_setup) ) {
            Log::Warn("failed to write command prompt, errno: {} ({})", errno, strerror(errno));
            I->CleanUp(); // Well, RIP
            return false;
        }

        // Apply any resize that arrived while the child was starting up.
        {
            const auto lock = std::lock_guard{I->lock};
            if( I->master_fd >= 0 && (static_cast<unsigned short>(I->term_sx) != child_term_sx ||
                                      static_cast<unsigned short>(I->term_sy) != child_term_sy) ) {
                Task::SetTermWindow(
                    I->master_fd, static_cast<unsigned short>(I->term_sx), static_cast<unsigned short>(I->term_sy));
            }
        }

        // Declare that we have a working shell BEFORE resuming read sources so early prompts or
        // immediate shell exit/EOF never observe TaskState::Inactive.
        I->SetState(TaskState::Shell);

        // Resume read sources on io_queue (serialized with CleanUp in case on_state_changed called Terminate).
        dispatch_sync_f(
            I->io_queue, I.get(), +[](void *_ctx) {
                auto *const me = static_cast<Impl *>(_ctx);
                if( me->master_source != nullptr && !me->master_source_resumed ) {
                    dispatch_resume(me->master_source);
                    me->master_source_resumed = true;
                }
                if( me->cwd_source != nullptr && !me->cwd_source_resumed ) {
                    dispatch_resume(me->cwd_source);
                    me->cwd_source_resumed = true;
                }
            });

        const auto lock = std::lock_guard{I->lock};
        return I->state != TaskState::Inactive && I->state != TaskState::Dead;
    }
    else { // fork_rc == 0
        // slave/child - async-signal-safe calls only (no allocations, libc locks, or exit()).
        SetupTermios(slave_fd);
        SetTermWindow(slave_fd, child_term_sx, child_term_sy);
        SetupHandlesAndSID(slave_fd);

        chdir(work_dir_cstr);

        if( child_remap_pipes ) {
            // setup piping for CWD prompt
            // using FDs g_PromptPipe/g_SemaphorePipe because Bash is closing fds [3,20) upon
            // opening in logon mode (our case)

            // This remapping has to be done "atomically" respecting that FDs can clobber each other
            if( child_cwd_write_fd != g_PromptPipe &&    //
                child_cwd_write_fd != g_SemaphorePipe && //
                child_sema_read_fd != g_PromptPipe &&    //
                child_sema_read_fd != g_SemaphorePipe ) {
                // Common/sane case: both FDs are different from each other and from the target ones, just dup2 them
                if( dup2(child_cwd_write_fd, g_PromptPipe) != g_PromptPipe )
                    _exit(-1);

                if( dup2(child_sema_read_fd, g_SemaphorePipe) != g_SemaphorePipe )
                    _exit(-1);
            }
            else if( child_cwd_write_fd == g_PromptPipe ) {
                // Lucky case: the cwd_pipe write end is already at the target fd, just need to dup2 the semaphore_pipe
                if( dup2(child_sema_read_fd, g_SemaphorePipe) != g_SemaphorePipe ) // safe if equal
                    _exit(-1);
            }
            else if( child_sema_read_fd == g_SemaphorePipe ) {
                // Lucky case: the semaphore_pipe read end is already at the target fd, just need to dup2 the cwd_pipe
                if( dup2(child_cwd_write_fd, g_PromptPipe) != g_PromptPipe ) // safe if equal
                    _exit(-1);
            }
            else if( child_cwd_write_fd == g_SemaphorePipe ) {
                // Unlucky case: the cwd_pipe write end is at the other target fd, need to move it somewhere else first
                const int tmp_cwd_pipe_fd = dup(child_cwd_write_fd);
                if( tmp_cwd_pipe_fd < 0 )
                    _exit(-1);
                if( dup2(child_sema_read_fd, g_SemaphorePipe) != g_SemaphorePipe )
                    _exit(-1);
                if( dup2(tmp_cwd_pipe_fd, g_PromptPipe) != g_PromptPipe )
                    _exit(-1);
            }
            else /* if( child_sema_read_fd == g_PromptPipe ) */ {
                // Unlucky case: the semaphore_pipe read end is at the other target fd, need to move it somewhere else
                // first
                const int tmp_semaphore_pipe_fd = dup(child_sema_read_fd);
                if( tmp_semaphore_pipe_fd < 0 )
                    _exit(-1);
                if( dup2(child_cwd_write_fd, g_PromptPipe) != g_PromptPipe )
                    _exit(-1);
                if( dup2(tmp_semaphore_pipe_fd, g_SemaphorePipe) != g_SemaphorePipe )
                    _exit(-1);
            }
        }

        // close all file descriptors except [0], [1], [2] and [g_PromptPipe][g_SemaphorePipe]
        const int buf_bytes = static_cast<int>(child_fd_buf.size() * sizeof(proc_fdinfo));
        const int list_rc = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, child_fd_buf.data(), buf_bytes);
        if( list_rc > 0 && list_rc < buf_bytes && (static_cast<size_t>(list_rc) % sizeof(proc_fdinfo)) == 0 ) {
            const size_t count = static_cast<size_t>(list_rc) / sizeof(proc_fdinfo);
            for( size_t i = 0; i < count; ++i ) {
                const int fd = child_fd_buf[i].proc_fd;
                if( fd >= 3 && fd != g_PromptPipe && fd != g_SemaphorePipe )
                    close(fd);
            }
        }
        else {
            for( long fd = 3; fd < fallback_max_fd; ++fd ) {
                if( fd != g_PromptPipe && fd != g_SemaphorePipe )
                    close(static_cast<int>(fd));
            }
        }

        // execution of the program
        execve(shell_path_cstr, shell_argv, child_envp.data());

        // we never get here in normal condition
        _exit(-1);
    }
}

void ShellTask::SetOnChildOutput(OnChildOutput _callback)
{
    const auto local = std::lock_guard{I->callback_lock};
    I->on_child_output = std::make_shared<OnChildOutput>(std::move(_callback));
}

void ShellTask::Impl::OnMasterSourceData()
{
    dispatch_assert_background_queue();
    const size_t estimated_size = dispatch_source_get_data(master_source);
    Log::Trace("OnMasterSourceData() estimated {} bytes available", estimated_size);
    if( estimated_size == 0 ) {
        // GCD reports dead FDs as zero available data
        OnShellDied();
        return;
    }

    if( master_fd < 0 )
        return;

    constexpr size_t kChunkBytes = 64uz * 1024;
    constexpr size_t kMaxCallbackBytes = 256uz * 1024;

    if( master_read_buf.size() < kMaxCallbackBytes )
        master_read_buf.resize(kMaxCallbackBytes);

    // Drain master_fd in a bounded non-blocking loop and coalesce into a single output callback.
    size_t total_drained = 0;
    size_t pending_emit = 0;
    while( total_drained < kMaxCallbackBytes ) {
        const bool suppressed = temporary_suppressed.load(std::memory_order_acquire);
        if( suppressed && pending_emit > 0 ) {
            DoCalloutOnChildOutput(master_read_buf.data(), pending_emit);
            pending_emit = 0;
        }

        const size_t write_offset = suppressed ? 0 : pending_emit;
        const size_t avail = std::min(kChunkBytes, kMaxCallbackBytes - std::max(total_drained, write_offset));
        if( avail == 0 )
            break;

        const ssize_t have_read = read(master_fd, master_read_buf.data() + write_offset, avail);
        if( have_read > 0 ) {
            const auto n = static_cast<size_t>(have_read);
            total_drained += n;
            if( !suppressed && !temporary_suppressed.load(std::memory_order_acquire) )
                pending_emit += n;
            continue;
        }
        if( have_read < 0 && errno == EINTR )
            continue;
        // EAGAIN, EWOULDBLOCK, EOF (0), or read error -> stop draining for this callback.
        break;
    }

    if( pending_emit > 0 )
        DoCalloutOnChildOutput(master_read_buf.data(), pending_emit);
}

void ShellTask::Impl::OnMasterWriteSourceReady()
{
    dispatch_assert_background_queue();
    const auto write_lock = std::lock_guard{master_write_lock};
    if( master_fd < 0 ) {
        pending_write_buf.clear();
        if( master_write_source != nullptr && master_write_source_resumed ) {
            dispatch_suspend(master_write_source);
            master_write_source_resumed = false;
        }
        return;
    }

    size_t written = 0;
    while( written < pending_write_buf.size() ) {
        const ssize_t rc = write(master_fd, pending_write_buf.data() + written, pending_write_buf.size() - written);
        if( rc > 0 ) {
            written += static_cast<size_t>(rc);
        }
        else if( rc < 0 && errno == EINTR ) {
            continue;
        }
        else {
            if( rc < 0 && errno != EAGAIN && errno != EWOULDBLOCK )
                pending_write_buf.clear();
            break;
        }
    }
    if( written > 0 && !pending_write_buf.empty() ) {
        if( written >= pending_write_buf.size() )
            pending_write_buf.clear();
        else
            pending_write_buf.erase(0, written);
    }
    if( pending_write_buf.empty() && master_write_source != nullptr && master_write_source_resumed ) {
        dispatch_suspend(master_write_source);
        master_write_source_resumed = false;
    }
}

void ShellTask::Impl::OnCwdSourceData()
{
    dispatch_assert_background_queue(); // must be called on io_queue
    const size_t estimated_size = dispatch_source_get_data(cwd_source);
    Log::Trace("OnCwdSourceData() estimated {} bytes available", estimated_size);
    if( estimated_size == 0 ) {
        // GCD reports dead FDs as zero available data
        OnShellDied();
        return;
    }

    constexpr size_t input_sz = 8192;
    char input[input_sz];
    const ssize_t have_read = read(cwd_pipe[0], input, input_sz);
    if( have_read > 0 ) {
        ProcessPwdPrompt(input, static_cast<int>(have_read));
    }
}

void ShellTask::Impl::OnMasterSourceCancellation()
{
    dispatch_assert_background_queue(); // must be called on io_queue
    Log::Trace("ShellTask::Impl::OnMasterSourceCancellation() called");
    assert(master_fd >= 0); // shall be closed later in DoCleanUp() but must be alive by now
    dispatch_group_leave(sources_cancel_group);
}

void ShellTask::Impl::OnMasterWriteSourceCancellation()
{
    dispatch_assert_background_queue(); // must be called on io_queue
    Log::Trace("ShellTask::Impl::OnMasterWriteSourceCancellation() called");
    assert(master_fd >= 0); // shall be closed later in DoCleanUp() but must be alive by now
    dispatch_group_leave(sources_cancel_group);
}

void ShellTask::Impl::OnCwdSourceCancellation()
{
    dispatch_assert_background_queue(); // must be called on io_queue
    Log::Trace("ShellTask::Impl::OnCwdSourceCancellation() called");
    assert(cwd_pipe[0] >= 0); // shall be closed later in DoCleanUp() but must be alive by now
    dispatch_group_leave(sources_cancel_group);
}

bool ShellTask::Impl::WriteOrQueueStartupBytes(std::string_view _data)
{
    const auto write_lock = std::lock_guard{master_write_lock};
    if( master_fd < 0 )
        return false;
    const auto res = WriteOrQueueAll(master_fd, pending_write_buf, _data, kMaxPendingWriteBytes);
    if( res.accepted && !pending_write_buf.empty() && master_write_source != nullptr && !master_write_source_resumed ) {
        dispatch_resume(master_write_source);
        master_write_source_resumed = true;
    }
    return res.accepted;
}

void ShellTask::Impl::DoCalloutOnChildOutput(const void *_d, size_t _sz)
{
    if( _sz && _d ) {
        callback_lock.lock();
        const auto clbk = on_child_output;
        callback_lock.unlock();

        if( clbk && *clbk )
            (*clbk)({static_cast<const std::byte *>(_d), _sz});
    }
}

static bool PathsEquivalent(std::string_view _a, std::string_view _b)
{
    const auto strip_trailing = [](std::string_view p) {
        while( p.size() > 1 && p.back() == '/' )
            p.remove_suffix(1);
        return p;
    };
    const auto na = strip_trailing(_a);
    const auto nb = strip_trailing(_b);
    if( na == nb )
        return true;
    std::error_code ec_a;
    std::error_code ec_b;
    const auto ca = std::filesystem::weakly_canonical(std::filesystem::path{na}, ec_a);
    const auto cb = std::filesystem::weakly_canonical(std::filesystem::path{nb}, ec_b);
    return !ec_a && !ec_b && ca == cb;
}

void ShellTask::Impl::ProcessPwdPrompt(const void *_d, int _sz)
{
    dispatch_assert_background_queue();
    std::string current_cwd;
    bool do_nr_hack = false;
    bool current_wd_changed = false;
    bool notify_pwd = false;

    std::string new_cwd(static_cast<const char *>(_d), _sz);
    while( !new_cwd.empty() && (new_cwd.back() == '\n' || new_cwd.back() == '\r') )
        new_cwd.pop_back();
    new_cwd = EnsureTrailingSlash(new_cwd);
    Log::Info("pwd prompt from shell_pid={}: {}", shell_pid.load(), new_cwd);

    std::string req_cwd_snapshot;
    std::string cwd_snapshot;
    bool need_equiv_check = false;
    bool transitioned_to_shell = false;
    {
        const auto lock_g = std::lock_guard{lock};

        current_cwd = cwd;
        cwd = new_cwd;
        ++prompts_seen;

        if( current_cwd != cwd ) {
            current_cwd = cwd;
            current_wd_changed = true;
        }

        if( temporary_suppressed.load(std::memory_order_acquire) ) {
            if( requested_cwd.empty() ) {
                temporary_suppressed.store(false, std::memory_order_release);
                suppressed_mismatches = 0;
                notify_pwd = true;
            }
            else {
                req_cwd_snapshot = requested_cwd;
                cwd_snapshot = cwd;
                need_equiv_check = true;
            }
        }
        else {
            notify_pwd = requested_cwd.empty();
        }

        if( !need_equiv_check && requested_cwd.empty() &&
            (state == TaskState::ProgramExternal || state == TaskState::ProgramInternal) ) {
            // shell just finished running something - transition back to Shell state outside lock
            transitioned_to_shell = EnqueueStateChangeLocked(TaskState::Shell);
        }
    }

    if( need_equiv_check ) {
        // Perform filesystem resolution outside lock to avoid stalling callers on slow volumes.
        const bool equiv = PathsEquivalent(req_cwd_snapshot, cwd_snapshot);
        const auto lock_g = std::lock_guard{lock};
        if( temporary_suppressed.load(std::memory_order_acquire) && requested_cwd == req_cwd_snapshot ) {
            if( equiv ) {
                temporary_suppressed.store(false, std::memory_order_release);
                suppressed_mismatches = 0;
                requested_cwd.clear();
                do_nr_hack = true;
            }
            else if( ++suppressed_mismatches >= 2 ) {
                // First mismatch is expected from the leading Ctrl+C before `cd`; a second mismatch
                // means `cd` itself failed, so stop suppressing output instead of wedging forever.
                temporary_suppressed.store(false, std::memory_order_release);
                suppressed_mismatches = 0;
                requested_cwd.clear();
            }
        }
        notify_pwd = requested_cwd.empty();
        if( requested_cwd.empty() && (state == TaskState::ProgramExternal || state == TaskState::ProgramInternal) ) {
            transitioned_to_shell = EnqueueStateChangeLocked(TaskState::Shell);
        }
    }

    if( transitioned_to_shell )
        FlushStateNotifications();

    if( do_nr_hack )
        DoCalloutOnChildOutput("\n\r", 2);

    write(semaphore_pipe[1], "OK\n\r", 4);

    if( notify_pwd )
        DoOnPwdPromptCallout(current_cwd, current_wd_changed);
}

void ShellTask::Impl::DoOnPwdPromptCallout(std::string_view _cwd, bool _changed) const
{
    Log::Trace("shell PID={} current working directory: '{}', changed={}", shell_pid.load(), _cwd, _changed);
    callback_lock.lock();
    const auto on_pwd = on_pwd_prompt;
    callback_lock.unlock();

    if( on_pwd && *on_pwd )
        (*on_pwd)(_cwd, _changed);
}

// Return, Ctrl+J, or Ctrl+C, which discards the line at a prompt: the shell no longer waits for more of the line.
static bool ContainsLineEnd(std::string_view _data) noexcept
{
    return std::ranges::any_of(_data, [](char _c) { return _c == '\r' || _c == '\n' || _c == '\x03'; });
}

std::optional<size_t> ShellTask::Impl::TryWriteWithoutBlocking(std::string_view _data)
{
    if( !master_write_lock.try_lock() )
        return std::nullopt;
    const auto write_lock = std::lock_guard{master_write_lock, std::adopt_lock};
    if( !pending_write_buf.empty() || master_fd < 0 )
        return std::nullopt;
    size_t written = 0;
    while( written < _data.size() ) {
        const ssize_t rc = write(master_fd, _data.data() + written, _data.size() - written);
        if( rc > 0 )
            written += static_cast<size_t>(rc);
        else if( rc < 0 && errno == EINTR )
            continue;
        else
            break; // e.g. EAGAIN: the terminal's input queue is full
    }
    return written;
}

bool ShellTask::Impl::EnqueueStateChangeLocked(TaskState _new_state)
{
    if( state == _new_state )
        return false;
    state = _new_state;
    pending_state_notifications.push_back(_new_state);
    return true;
}

void ShellTask::Impl::FlushStateNotifications()
{
    std::unique_lock lock_g{lock};
    if( delivering_state_notifications || pending_state_notifications.empty() )
        return;
    delivering_state_notifications = true;
    delivering_state_thread = std::this_thread::get_id();
    while( !pending_state_notifications.empty() ) {
        const TaskState next_state = pending_state_notifications.front();
        pending_state_notifications.pop_front();
        lock_g.unlock();
        try {
            DoOnStateChangedCallout(next_state);
        } catch( ... ) {
            lock_g.lock();
            delivering_state_notifications = false;
            delivering_state_thread = {};
            state_notifications_cv.notify_all();
            throw;
        }
        lock_g.lock();
    }
    delivering_state_notifications = false;
    delivering_state_thread = {};
    state_notifications_cv.notify_all();
}

void ShellTask::Impl::WaitForStateNotificationsDrained()
{
    while( true ) {
        std::unique_lock lock_g{lock};
        if( delivering_state_notifications && delivering_state_thread == std::this_thread::get_id() ) {
            // Re-entrant Terminate() from inside on_state_changed: the outer FlushStateNotifications() frame on
            // this thread will drain any newly enqueued notifications once the active callback returns.
            return;
        }
        state_notifications_cv.wait(lock_g, [this] { return !delivering_state_notifications; });
        if( pending_state_notifications.empty() )
            return;
        lock_g.unlock();
        FlushStateNotifications();
    }
}

void ShellTask::Impl::DoOnStateChangedCallout(TaskState _new_state) const
{
    callback_lock.lock();
    const auto callback = on_state_changed;
    callback_lock.unlock();

    if( callback && *callback )
        (*callback)(_new_state);
}

Task::WriteQueueResult
ShellTask::Impl::WriteChildInputLocked(std::string_view _data, size_t &_pending_size_out, int &_errno_out)
{
    const auto write_lock = std::lock_guard{master_write_lock};
    if( master_fd < 0 ) {
        _pending_size_out = 0;
        _errno_out = EBADF;
        return {.accepted = false, .written_now = 0, .hard_error = true};
    }
    const auto res = WriteOrQueueAll(master_fd, pending_write_buf, _data, kMaxPendingWriteBytes);
    _errno_out = res.hard_error ? errno : 0;
    _pending_size_out = pending_write_buf.size();
    if( res.accepted && !pending_write_buf.empty() && master_write_source != nullptr && !master_write_source_resumed ) {
        dispatch_resume(master_write_source);
        master_write_source_resumed = true;
    }
    return res;
}

static void LogRejectedWrite(size_t _data_size, size_t _pending_size, bool _hard_error, int _err)
{
    if( _hard_error ) {
        std::cerr << "write( m_MasterFD, _data.data(), _data.size() ) failed with errno " << _err << '\n';
    }
    else {
        Log::Warn("Rejecting oversized PTY input write of {} bytes (pending: {}, cap: {})",
                  _data_size,
                  _pending_size,
                  size_t{16} * 1024 * 1024);
    }
}

void ShellTask::WriteChildInput(std::string_view _data)
{
    if( I->state == TaskState::Inactive || I->state == TaskState::Dead )
        return;
    if( _data.empty() )
        return;

    WriteQueueResult res;
    size_t pending_size = 0;
    int write_errno = 0;
    bool state_changed = false;
    {
        const auto lock = std::lock_guard{I->lock};
        if( I->state == TaskState::Inactive || I->state == TaskState::Dead )
            return;
        res = I->WriteChildInputLocked(_data, pending_size, write_errno);
        const bool should_mark_busy = (res.accepted && (_data.back() == '\n' || _data.back() == '\r')) ||
                                      (!res.accepted && res.hard_error && res.written_now > 0 &&
                                       ContainsLineEnd(_data.substr(0, res.written_now)));
        if( should_mark_busy && I->state == TaskState::Shell ) {
            state_changed = I->EnqueueStateChangeLocked(TaskState::ProgramInternal);
        }
    }

    if( !res.accepted )
        LogRejectedWrite(_data.size(), pending_size, res.hard_error, write_errno);
    if( state_changed )
        I->FlushStateNotifications();
}

ShellTask::CommandResult ShellTask::WriteCommandAtIdlePrompt(std::string_view _line)
{
    if( _line.empty() || _line.back() != '\n' )
        return CommandResult::Failed; // only whole lines

    CommandResult result = CommandResult::Failed;
    bool state_changed = false;
    {
        // Checking and writing under one lock: ProcessPwdPrompt() can't change the state in between. The write
        // neither blocks nor waits for another writer (see TryWriteWithoutBlocking()), so holding the lock can't keep
        // the shell's prompt hook or another thread waiting for it.
        const auto lock = std::lock_guard{I->lock};
        if( !I->IsIdleLocked() )
            return CommandResult::Busy;

        // Set before writing, so that the prompt of a fast command can't arrive before it. The observer is told once
        // the outcome is known and the lock is released.
        I->state = TaskState::ProgramExternal;
        const std::optional<size_t> written = I->TryWriteWithoutBlocking(_line);
        if( !written ) {
            I->state = TaskState::Shell;
            return CommandResult::Busy; // another thread is writing to the terminal
        }
        if( *written == _line.size() ) {
            result = CommandResult::Sent;
            state_changed = true;
        }
        else {
            Log::Warn("failed to write a command line, {} of {} bytes written", *written, _line.size());
            if( ContainsLineEnd(_line.substr(0, *written)) )
                state_changed = true; // the shell got a line and is busy with it until its next prompt
            else
                I->state = TaskState::Shell; // nothing written, or only the start of a line that waits at the prompt
        }
        if( state_changed )
            I->pending_state_notifications.push_back(TaskState::ProgramExternal);
    }
    if( state_changed )
        I->FlushStateNotifications();
    return result;
}

void ShellTask::Impl::CleanUp()
{
    // first we must ensure that the dispatch sources (if any) are cancelled BEFORE calling DoCleanUp()
    dispatch_group_async_f(
        io_group, io_queue, this, +[](void *_ctx) {
            Impl *me = static_cast<Impl *>(_ctx);
            if( me->master_source != nullptr ) {
                dispatch_source_cancel(me->master_source);
                if( !me->master_source_resumed ) {
                    dispatch_resume(me->master_source);
                    me->master_source_resumed = true;
                }
            }
            if( me->master_write_source != nullptr ) {
                const auto write_lock = std::lock_guard{me->master_write_lock};
                me->pending_write_buf.clear();
                dispatch_source_cancel(me->master_write_source);
                if( !me->master_write_source_resumed ) {
                    dispatch_resume(me->master_write_source);
                    me->master_write_source_resumed = true;
                }
            }
            if( me->cwd_source != nullptr ) {
                dispatch_source_cancel(me->cwd_source);
                if( !me->cwd_source_resumed ) {
                    dispatch_resume(me->cwd_source);
                    me->cwd_source_resumed = true;
                }
            }
        });
    // wait until cancellation request completes, then wait for all source cancel handlers before
    // closing FDs so kqueue deregistration never races FD reuse.
    dispatch_group_wait(io_group, DISPATCH_TIME_FOREVER);
    dispatch_group_wait(sources_cancel_group, DISPATCH_TIME_FOREVER);

    // next dispatch a request for the cleanup and wait until it completes
    dispatch_group_async_f(io_group, io_queue, this, +[](void *_ctx) { static_cast<Impl *>(_ctx)->DoCleanUp(); });
    dispatch_group_wait(io_group, DISPATCH_TIME_FOREVER);
    WaitForStateNotificationsDrained();
}

void ShellTask::Impl::DoCleanUp()
{
    // this method shall be called only on the io_queue.
    dispatch_assert_background_queue();
    bool state_changed = false;
    {
        const std::lock_guard lockg{lock};

        if( shell_pid > 0 ) {
            const int pid = shell_pid;
            shell_pid = -1;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), [pid] {
                KillAndReap(pid, std::chrono::milliseconds(400), std::chrono::milliseconds(1000));
            });
        }

        if( master_source != nullptr ) {
            // the source must be already cancelled before sheduling this cleanup call
            assert(dispatch_source_testcancel(master_source));
            dispatch_release(master_source);
            master_source = nullptr;
            master_source_resumed = false;
        }

        if( master_write_source != nullptr ) {
            const auto write_lock = std::lock_guard{master_write_lock};
            pending_write_buf.clear();
            assert(dispatch_source_testcancel(master_write_source));
            dispatch_release(master_write_source);
            master_write_source = nullptr;
            master_write_source_resumed = false;
        }

        if( cwd_source != nullptr ) {
            // the source must be already cancelled before sheduling this cleanup call
            assert(dispatch_source_testcancel(cwd_source));
            dispatch_release(cwd_source);
            cwd_source = nullptr;
            cwd_source_resumed = false;
        }

        if( master_fd >= 0 ) {
            const auto write_lock = std::lock_guard{master_write_lock};
            close(master_fd);
            master_fd = -1;
        }

        if( cwd_pipe[0] >= 0 ) {
            close(cwd_pipe[0]);
            cwd_pipe[0] = cwd_pipe[1] = -1;
        }

        if( semaphore_pipe[1] >= 0 ) {
            close(semaphore_pipe[1]);
            semaphore_pipe[0] = semaphore_pipe[1] = -1;
        }

        if( !tcsh_cwd_path.empty() ) {
            unlink(tcsh_cwd_path.c_str());
            tcsh_cwd_path.clear();
        }

        if( !tcsh_semaphore_path.empty() ) {
            unlink(tcsh_semaphore_path.c_str());
            tcsh_semaphore_path.clear();
        }

        temporary_suppressed.store(false, std::memory_order_release);
        suppressed_mismatches = 0;
        requested_cwd = "";
        cwd = "";
        prompts_seen = 0;

        state_changed = EnqueueStateChangeLocked(TaskState::Inactive);
    }

    if( state_changed )
        FlushStateNotifications();
}

void ShellTask::Impl::DrainMasterOutput()
{
    dispatch_assert_background_queue();
    if( master_fd < 0 )
        return;

    constexpr size_t kChunkBytes = 64uz * 1024;
    constexpr size_t kMaxDrainBytes = 256uz * 1024;
    if( master_read_buf.size() < kMaxDrainBytes )
        master_read_buf.resize(kMaxDrainBytes);

    size_t total_drained = 0;
    size_t pending_emit = 0;
    while( total_drained < kMaxDrainBytes ) {
        const bool suppressed = temporary_suppressed.load(std::memory_order_acquire);
        if( suppressed && pending_emit > 0 ) {
            DoCalloutOnChildOutput(master_read_buf.data(), pending_emit);
            pending_emit = 0;
        }
        const size_t write_offset = suppressed ? 0 : pending_emit;
        const size_t avail = std::min(kChunkBytes, kMaxDrainBytes - std::max(total_drained, write_offset));
        if( avail == 0 )
            break;

        ssize_t have_read = 0;
        int read_errno = 0;
        {
            const auto write_lock = std::lock_guard{master_write_lock};
            if( master_fd < 0 )
                break;
            have_read = read(master_fd, master_read_buf.data() + write_offset, avail);
            if( have_read < 0 )
                read_errno = errno;
        }

        if( have_read > 0 ) {
            const auto n = static_cast<size_t>(have_read);
            total_drained += n;
            Log::Trace("DrainMasterOutput() drained {} bytes", have_read);
            if( !suppressed && !temporary_suppressed.load(std::memory_order_acquire) )
                pending_emit += n;
            continue;
        }
        if( have_read < 0 && read_errno == EINTR )
            continue;
        break;
    }

    if( pending_emit > 0 )
        DoCalloutOnChildOutput(master_read_buf.data(), pending_emit);
}

void ShellTask::Impl::OnShellDied()
{
    dispatch_assert_background_queue();
    Log::Info("shell has died, pid={}", shell_pid.load());

    // no need to call it if PID is already set to invalid - we're in closing state
    if( shell_pid <= 0 )
        return; // wtf this even is??
    if( state == TaskState::Dead || state == TaskState::Inactive )
        return; // guard against competing calls from two GCD callbacks (master and cwd fds)

    // cwd_source EOF can arrive on io_queue before master_source reads the shell's final buffered PTY output.
    DrainMasterOutput();

    bool transitioned_to_dead = false;
    {
        const auto lock_g = std::lock_guard{lock};
        if( state != TaskState::Dead && state != TaskState::Inactive ) {
            transitioned_to_dead = EnqueueStateChangeLocked(TaskState::Dead);
        }
    }
    if( !transitioned_to_dead )
        return;
    FlushStateNotifications();

    if( master_source != nullptr ) {
        dispatch_source_cancel(master_source);
        if( !master_source_resumed ) {
            dispatch_resume(master_source);
            master_source_resumed = true;
        }
    }
    if( master_write_source != nullptr ) {
        const auto write_lock = std::lock_guard{master_write_lock};
        pending_write_buf.clear();
        dispatch_source_cancel(master_write_source);
        if( !master_write_source_resumed ) {
            dispatch_resume(master_write_source);
            master_write_source_resumed = true;
        }
    }
    if( cwd_source != nullptr ) {
        dispatch_source_cancel(cwd_source);
        if( !cwd_source_resumed ) {
            dispatch_resume(cwd_source);
            cwd_source_resumed = true;
        }
    }
    dispatch_group_enter(io_group);
    dispatch_group_notify_f(
        sources_cancel_group, io_queue, this, +[](void *_ctx) {
            auto *const me = static_cast<Impl *>(_ctx);
            me->DoCleanUp();
            dispatch_group_leave(me->io_group);
        });
}

void ShellTask::Impl::SetState(TaskState _new_state)
{
    bool changed = false;
    {
        const auto lock_g = std::lock_guard{lock};
        changed = EnqueueStateChangeLocked(_new_state);
    }
    if( changed )
        FlushStateNotifications();
}

bool ShellTask::ChDir(const std::filesystem::path &_new_cwd)
{
    if( I->state != TaskState::Shell )
        return false;

    const auto requested_cwd = EnsureTrailingSlash(_new_cwd.generic_string());
    if( !IsSafeForShellFeed(requested_cwd) )
        return false;

    std::string current_cwd;
    {
        const auto lock = std::lock_guard{I->lock};
        current_cwd = I->cwd;
    }
    if( PathsEquivalent(current_cwd, requested_cwd) )
        return false; // do nothing if current working directory is the same as requested

    // file I/O here
    if( !IsDirectoryAvailableForBrowsing(requested_cwd) )
        return false;

    // now compose a command to feed the shell with
    std::string child_feed;
    // pass ctrl+C to shell to ensure that no previous user input (if any) will stay
    child_feed += '\003';
    child_feed += " cd -- ";
    // cd command don't like trailing slashes, so remove it
    child_feed += EscapeShellFeed(EnsureNoTrailingSlash(requested_cwd));
    child_feed += '\n';

    // Admit the write and update suppression/requested_cwd/state atomically under I->lock so a rejected
    // write never wedges output suppression or requested_cwd waiting for a prompt that won't arrive, while
    // an accepted write immediately marks the shell busy.
    WriteQueueResult res;
    size_t pending_size = 0;
    int write_errno = 0;
    bool admitted = false;
    bool state_changed = false;
    {
        const auto lock = std::lock_guard{I->lock};
        if( I->state != TaskState::Shell || !I->requested_cwd.empty() )
            return false;
        res = I->WriteChildInputLocked(child_feed, pending_size, write_errno);
        if( res.accepted ) {
            I->temporary_suppressed.store(
                true, std::memory_order_release); // will show no output of shell when changing a directory
            I->suppressed_mismatches = 0;
            I->requested_cwd = requested_cwd;
            state_changed = I->EnqueueStateChangeLocked(TaskState::ProgramInternal);
            admitted = true;
        }
        else if( res.hard_error && res.written_now > 0 &&
                 ContainsLineEnd(std::string_view{child_feed}.substr(0, res.written_now)) ) {
            state_changed = I->EnqueueStateChangeLocked(TaskState::ProgramInternal);
        }
    }
    if( !res.accepted )
        LogRejectedWrite(child_feed.size(), pending_size, res.hard_error, write_errno);
    if( state_changed )
        I->FlushStateNotifications();
    return admitted;
}

bool ShellTask::IsCurrentWD(const std::string_view _what) const
{
    // Compared without the lock: comparing the folders does file I/O, which may take long, e.g. on a stalled volume.
    std::string cwd;
    {
        const auto lock = std::lock_guard{I->lock};
        cwd = I->cwd;
    }
    return PathsEquivalent(cwd, _what);
}

void ShellTask::Execute(const char *_short_fn, const char *_at, const char *_parameters)
{
    if( I->state != TaskState::Shell )
        return;

    if( _short_fn == nullptr || _short_fn[0] == '\0' )
        return;
    const std::string_view short_fn{_short_fn};
    if( short_fn.contains('/') || !IsSafeForShellFeed(short_fn) )
        return;
    if( _at != nullptr && !IsSafeForShellFeed(_at) )
        return;
    if( _parameters != nullptr && !IsSafeForShellFeed(_parameters) )
        return;

    const std::string cmd = EscapeShellFeed(short_fn);

    // process cwd stuff if any
    std::optional<std::string> cwd;
    if( _at != nullptr ) {
        cwd = _at;

        // cd command don't like trailing slashes
        if( utility::PathManip::HasTrailingSlash(*cwd) && cwd->length() > 1 )
            cwd->pop_back();

        if( IsCurrentWD(*cwd) ) {
            cwd.reset();
        }
        else {
            if( !IsDirectoryAvailableForBrowsing(*cwd) ) // file I/O here
                return;
        }
    }

    std::string input;
    if( cwd )
        input = fmt::format("cd -- {} && ./{}{}{}\n",
                            EscapeShellFeed(*cwd),
                            cmd,
                            _parameters != nullptr ? " " : "",
                            _parameters != nullptr ? _parameters : "");
    else
        input = fmt::format(
            "./{}{}{}\n", cmd, _parameters != nullptr ? " " : "", _parameters != nullptr ? _parameters : "");

    WriteQueueResult res;
    size_t pending_size = 0;
    int write_errno = 0;
    bool state_changed = false;
    {
        const auto lock = std::lock_guard{I->lock};
        if( I->state != TaskState::Shell || !I->requested_cwd.empty() )
            return;
        res = I->WriteChildInputLocked(input, pending_size, write_errno);
        if( res.accepted || (res.hard_error && res.written_now > 0 &&
                             ContainsLineEnd(std::string_view{input}.substr(0, res.written_now))) ) {
            state_changed = I->EnqueueStateChangeLocked(TaskState::ProgramExternal);
        }
    }
    if( !res.accepted )
        LogRejectedWrite(input.size(), pending_size, res.hard_error, write_errno);
    if( state_changed )
        I->FlushStateNotifications();
}

void ShellTask::ExecuteWithFullPath(const std::filesystem::path &_binary_path,
                                    std::span<const std::string> _arguments,
                                    const std::filesystem::path &_at)
{
    if( I->state != TaskState::Shell )
        return;

    if( _binary_path.empty() || !IsSafeForShellFeed(_binary_path.native()) )
        return;
    if( !_at.empty() && !IsSafeForShellFeed(_at.native()) )
        return;
    for( const auto &arg : _arguments ) {
        if( !IsSafeForShellFeed(arg) )
            return;
    }

    std::optional<std::string> target_cwd;
    if( !_at.empty() ) {
        std::string dir = _at.native();
        if( utility::PathManip::HasTrailingSlash(dir) && dir.length() > 1 )
            dir.pop_back();
        if( !IsCurrentWD(dir) && IsDirectoryAvailableForBrowsing(dir) )
            target_cwd = std::move(dir);
    }

    std::string cmd;
    if( target_cwd ) {
        cmd = "cd -- ";
        cmd += EscapeShellFeed(*target_cwd);
        cmd += " && ";
    }
    cmd += EscapeShellFeed(_binary_path.native());
    for( auto &arg : _arguments ) {
        cmd += ' ';
        cmd += EscapeShellFeed(arg);
    }
    cmd += '\n';

    WriteQueueResult res;
    size_t pending_size = 0;
    int write_errno = 0;
    bool state_changed = false;
    {
        const auto lock = std::lock_guard{I->lock};
        if( I->state != TaskState::Shell || !I->requested_cwd.empty() )
            return;
        res = I->WriteChildInputLocked(cmd, pending_size, write_errno);
        if( res.accepted || (res.hard_error && res.written_now > 0 &&
                             ContainsLineEnd(std::string_view{cmd}.substr(0, res.written_now))) ) {
            state_changed = I->EnqueueStateChangeLocked(TaskState::ProgramExternal);
        }
    }
    if( !res.accepted )
        LogRejectedWrite(cmd.size(), pending_size, res.hard_error, write_errno);
    if( state_changed )
        I->FlushStateNotifications();
}

std::vector<std::string> ShellTask::ChildrenList() const
{
    if( I->state == TaskState::Inactive || I->state == TaskState::Dead || I->shell_pid < 0 )
        return {};

    size_t proc_cnt = 0;
    kinfo_proc *proc_list;
    if( nc::utility::GetBSDProcessList(&proc_list, &proc_cnt) != 0 )
        return {};

    std::array<char, 16384> mem_buffer;
    std::pmr::monotonic_buffer_resource mem_resource(mem_buffer.data(), mem_buffer.size());

    // copy kinfo_proc into a more usage datastructure
    struct Proc {
        pid_t pid;
        pid_t ppid;
        const char *name;
    };
    std::pmr::vector<Proc> procs(&mem_resource);
    for( size_t i = 0; i < proc_cnt; ++i ) {
        procs.emplace_back(Proc{.pid = proc_list[i].kp_proc.p_pid,
                                .ppid = proc_list[i].kp_eproc.e_ppid,
                                .name = proc_list[i].kp_proc.p_comm});
    }

    struct PPidLess {
        bool operator()(const Proc &lhs, const Proc &rhs) const noexcept { return lhs.ppid < rhs.ppid; }
        bool operator()(const Proc &lhs, pid_t rhs) const noexcept { return lhs.ppid < rhs; }
        bool operator()(pid_t lhs, const Proc &rhs) const noexcept { return lhs < rhs.ppid; }
    };

    // sort by parent pid O(nlogn)
    std::ranges::sort(procs, PPidLess{});

    // names of the sub-processes, sorted by depth
    std::vector<std::string> result;

    // for each parent pid in the queue:
    std::queue<pid_t, std::pmr::deque<pid_t>> parent_pids{std::pmr::deque<pid_t>(&mem_resource)};
    parent_pids.push(I->shell_pid);
    while( !parent_pids.empty() ) {
        const pid_t ppid = parent_pids.front();
        parent_pids.pop();

        // find all processes with this specific ppid, O(logn), get their names and add their pids at the tail of the
        // queue
        const auto range = std::equal_range(procs.begin(), procs.end(), ppid, PPidLess{}); // NOLINT
        for( auto it = range.first; it != range.second; ++it ) {
            const pid_t pid = it->pid;
            char path_buffer[PROC_PIDPATHINFO_MAXSIZE] = {0};
            const int rc = proc_pidpath(pid, path_buffer, sizeof(path_buffer));
            if( rc >= 0 ) {
                // a proper 'long' version based on a filepath
                const auto name = nc::utility::PathManip::Filename(path_buffer);
                result.emplace_back(name);
            }
            else {
                // 'short' backup version
                result.emplace_back(it->name);
            }
            parent_pids.push(pid);
        }
    }

    free(proc_list);
    return result;
}

// True if a live process other than _except belongs to the process group _pgid. Zombies are skipped: they have ended
// and can't read from the terminal. Nothing if the system can't tell.
static std::optional<bool> HasOtherLiveProcessInGroup(pid_t _pgid, pid_t _except)
{
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PGRP, _pgid};
    for( int attempt = 0; attempt != 4; ++attempt ) {
        size_t size = 0;
        if( sysctl(mib, 4, nullptr, &size, nullptr, 0) != 0 )
            return std::nullopt;
        // Room for a few more processes that may start meanwhile.
        std::vector<kinfo_proc> procs((size / sizeof(kinfo_proc)) + 4);
        size = procs.size() * sizeof(kinfo_proc);
        if( sysctl(mib, 4, procs.data(), &size, nullptr, 0) != 0 ) {
            if( errno == ENOMEM )
                continue; // the group has grown in between
            return std::nullopt;
        }
        procs.resize(size / sizeof(kinfo_proc));
        return std::ranges::any_of(procs, [_except](const kinfo_proc &_proc) {
            return _proc.kp_proc.p_pid != _except && _proc.kp_proc.p_stat != SZOMB;
        });
    }
    return std::nullopt;
}

bool ShellTask::Impl::IsIdleLocked() const
{
    if( state != TaskState::Shell || prompts_seen == 0 || temporary_suppressed.load(std::memory_order_acquire) ||
        !requested_cwd.empty() || master_fd < 0 || shell_pid <= 0 )
        return false;
    const pid_t pid = shell_pid;
    const pid_t pgid = getpgid(pid);
    if( pgid < 0 )
        return false;
    if( tcgetpgrp(master_fd) != pgid )
        return false; // a job runs in the foreground, or the terminal can't tell
    // E.g. a command substitution, or a program started by a key binding of the line editor.
    const std::optional<bool> others = HasOtherLiveProcessInGroup(pgid, pid);
    return others.has_value() && !*others;
}

bool ShellTask::IsAtIdlePrompt() const
{
    // master_fd is closed under this lock when the shell is cleaned up.
    const auto lock = std::lock_guard{I->lock};
    return I->IsIdleLocked();
}

int ShellTask::ShellPID() const
{
    return I->shell_pid;
}

int ShellTask::ShellChildPID() const
{
    if( I->state == TaskState::Inactive || I->state == TaskState::Dead || I->state == TaskState::Shell ||
        I->shell_pid < 0 )
        return -1;

    size_t proc_cnt = 0;
    kinfo_proc *proc_list;
    if( nc::utility::GetBSDProcessList(&proc_list, &proc_cnt) != 0 )
        return -1;

    int child_pid = -1;

    for( size_t i = 0; i < proc_cnt; ++i ) {
        const int pid = proc_list[i].kp_proc.p_pid;
        const int ppid = proc_list[i].kp_eproc.e_ppid;
        if( ppid == I->shell_pid ) {
            child_pid = pid;
            break;
        }
    }

    free(proc_list);
    return child_pid;
}

std::string ShellTask::CWD() const
{
    const std::lock_guard<std::mutex> lock(I->lock);
    return I->cwd;
}

void ShellTask::ResizeWindow(int _sx, int _sy)
{
    const auto lock = std::lock_guard{I->lock};
    if( I->term_sx == _sx && I->term_sy == _sy )
        return;

    I->term_sx = _sx;
    I->term_sy = _sy;

    if( I->state != TaskState::Inactive && I->state != TaskState::Dead && I->master_fd >= 0 )
        Task::SetTermWindow(I->master_fd, static_cast<unsigned short>(_sx), static_cast<unsigned short>(_sy));
}

void ShellTask::Terminate()
{
    I->CleanUp();
}

void ShellTask::SetOnPwdPrompt(OnPwdPrompt _callback)
{
    auto callback = to_shared_ptr(std::move(_callback));
    I->callback_lock.lock();
    I->on_pwd_prompt = std::move(callback);
    I->callback_lock.unlock();
}

void ShellTask::SetOnStateChange(OnStateChange _callback)
{
    auto callback = to_shared_ptr(std::move(_callback));
    I->callback_lock.lock();
    I->on_state_changed = std::move(callback);
    I->callback_lock.unlock();
}

ShellTask::TaskState ShellTask::State() const
{
    return I->state;
}

void ShellTask::SetShellPath(const std::filesystem::path &_path)
{
    // that's the raw shell path
    I->shell_path = _path;

    // for now we decide a shell type from the raw input
    I->shell_type = DetectShellType(_path.native());

    // try to resolve it in case it's a symlink. Sync I/O here!
    if( auto symlink = TryToResolve(I->shell_path) ) {
        I->shell_resolved_path = std::move(*symlink);
    }
    else {
        I->shell_resolved_path = I->shell_path;
    }
}

void ShellTask::SetEnvVar(const std::string_view _var, const std::string_view _value)
{
    I->custom_env_vars.emplace_back(_var, _value);
}

void ShellTask::AddCustomShellArgument(std::string_view argument)
{
    if( argument.empty() )
        return;
    I->custom_shell_args.emplace_back(argument);
}

ShellTask::ShellType ShellTask::GetShellType() const
{
    return I->shell_type;
}

std::string ShellTask::ComposePromptCommand() const
{
    // setup pwd feedback
    // this braindead construct creates a two-way communication channel between a shell and NC:
    // 1) the shell is about to print a command prompt
    // 2) PROMPT_COMMAND/precmd is executed by the shell
    // 2.a) current directory is told to NC through the pwd pipe
    // 2.b) shell is blocked until NC responds via the semaphore pipe
    // 2.c) NC processes the pwd notification (hopefully) and writes into the semaphore pipe
    // 2.d) data from that semaphore is read and the shell is unblocked
    // 3) the shell resumes
    const int pid = I->shell_pid;
    if( I->shell_type == ShellType::Bash )
        return fmt::format(" __nc_prompt_cmd(){{ local _nc_rc=$?; if [ $$ -eq {} ]; then pwd>&20; read -r _nc_sema "
                           "<&21; fi; return $_nc_rc; }}; "
                           "if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == \"declare -a\"* ]]; then "
                           "PROMPT_COMMAND+=(__nc_prompt_cmd); else "
                           "PROMPT_COMMAND=\"${{PROMPT_COMMAND:+${{PROMPT_COMMAND%;}}; }}__nc_prompt_cmd\"; fi\n",
                           pid);
    else if( I->shell_type == ShellType::ZSH )
        return fmt::format(" __nc_precmd(){{ local __nc_rc=$?; if [ $$ -eq {} ]; then pwd>&20; local __nc_sema; read "
                           "-r __nc_sema <&21; fi; return $__nc_rc; }}; "
                           "typeset -ga precmd_functions; precmd_functions+=(__nc_precmd)\n",
                           pid);
    else if( I->shell_type == ShellType::TCSH )
        return fmt::format(" alias precmd 'if ( $$ == {} ) pwd>>{};dd if={} of=/dev/null bs=4 count=1 >&/dev/null'\n",
                           pid,
                           I->tcsh_cwd_path,
                           I->tcsh_semaphore_path);
    else
        return {};
}

} // namespace nc::term
