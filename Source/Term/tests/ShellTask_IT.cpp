// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.

#include "Tests.h"
#include "AtomicHolder.h"

#include <Base/CommonPaths.h>
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <Base/mach_time.h>
#include <ShellTask.h>
#include <SingleTask.h>
#include <Terminal.h>
#include <Utility/SystemInformation.h>
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <fcntl.h>
#include <fmt/format.h>
#include <fmt/std.h>
#include <fstream>
#include <functional>
#include <future>
#include <libproc.h>
#include <magic_enum.hpp>
#include <mutex>
#include <numeric>
#include <sys/param.h>
#include <sys/proc_info.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <unordered_map>

#pragma clang diagnostic ignored "-Wframe-larger-than="

using namespace nc;
using namespace nc::term;
using nc::base::CommonPaths;
using TaskState = ShellTask::TaskState;
using namespace std::chrono_literals;
#define PREFIX "nc::term::ShellTask "

[[maybe_unused]] static std::string RightPad(std::string _input, size_t _to, char _with = ' ')
{
    if( _input.size() < _to )
        _input.append(_to - _input.size(), _with);
    return _input;
}

static bool WaitChildrenListToBecome(const ShellTask &_shell,
                                     const std::vector<std::string> &_expected,
                                     std::chrono::nanoseconds _deadline,
                                     std::chrono::nanoseconds _poll_period)
{
    const auto deadline = nc::base::machtime() + _deadline;
    while( true ) {
        const auto list = _shell.ChildrenList();
        if( list == _expected )
            return true;
        if( nc::base::machtime() >= deadline )
            return false;
        std::this_thread::sleep_for(_poll_period);
    }
}

static bool WaitUntilProcessDies(int _pid, std::chrono::nanoseconds _deadline, std::chrono::nanoseconds _poll_period)
{
    const auto deadline = nc::base::machtime() + _deadline;
    while( true ) {
        const bool dead = kill(_pid, 0) < 0;
        if( dead && errno == ESRCH )
            return true;
        if( nc::base::machtime() >= deadline )
            return false;
        std::this_thread::sleep_for(_poll_period);
    }
}

// get all fs files, pipes and sockets
static std::vector<int> GetAllFileDescriptors()
{
    // TODO: move this to nc::base and cover with tests
    const int pid = getpid();
    const int buffer_size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nullptr, 0);
    if( buffer_size == -1 ) {
        abort();
    }

    std::vector<proc_fdinfo> fdinfos(buffer_size / sizeof(proc_fdinfo));

    const int rc =
        proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fdinfos.data(), static_cast<int>(fdinfos.size() * sizeof(proc_fdinfo)));
    if( rc < 0 )
        abort();

    std::vector<int> res;
    for( const auto &info : fdinfos )
        if( info.proc_fdtype == PROX_FDTYPE_VNODE || info.proc_fdtype == PROX_FDTYPE_PIPE ||
            info.proc_fdtype == PROX_FDTYPE_SOCKET )
            res.emplace_back(info.proc_fd);

    std::ranges::sort(res);

    return res;
}

TEST_CASE(PREFIX "Inactive -> Shell -> Terminate - Inactive")
{
    ShellTask shell;
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    SECTION("/bin/csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    QueuedAtomicHolder<ShellTask::TaskState> shell_state(shell.State());
    REQUIRE(shell.State() == TaskState::Inactive);

    shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });

    REQUIRE(shell.Launch(CommonPaths::AppTemporaryDirectory()));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    const int pid = shell.ShellPID();
    REQUIRE(pid >= 0);

    shell.Terminate();
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Inactive));
    REQUIRE(WaitUntilProcessDies(pid, 5s, 1ms));
}

TEST_CASE(PREFIX "Inactive -> Shell -> ProgramInternal (exit) -> Dead -> Inactive")
{
    QueuedAtomicHolder<ShellTask::TaskState> shell_state(ShellTask::TaskState::Inactive);
    ShellTask shell;
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    SECTION("/bin/csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });
    REQUIRE(shell.State() == TaskState::Inactive);
    REQUIRE(shell.Launch(CommonPaths::AppTemporaryDirectory()));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    shell.WriteChildInput("exit\r");
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramInternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Dead));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Inactive));
}

TEST_CASE(PREFIX "Inactive -> Shell -> ProgramInternal (vi) -> Shell -> Terminate -> Inactive")
{
    ShellTask shell;
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    SECTION("/bin/csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    QueuedAtomicHolder<ShellTask::TaskState> shell_state(shell.State());
    shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });
    REQUIRE(shell.State() == TaskState::Inactive);
    REQUIRE(shell.Launch(CommonPaths::AppTemporaryDirectory()));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    shell.WriteChildInput("vi\r");
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramInternal));
    shell.WriteChildInput(":q\r");
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    shell.Terminate();
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Inactive));
}

TEST_CASE(PREFIX "Inactive -> Shell -> ProgramExternal (vi) -> Shell -> Terminate -> Inactive")
{
    ShellTask shell;
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    SECTION("/bin/csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    QueuedAtomicHolder<ShellTask::TaskState> shell_state(shell.State());
    shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });
    REQUIRE(shell.State() == TaskState::Inactive);
    REQUIRE(shell.Launch(CommonPaths::AppTemporaryDirectory()));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    shell.ExecuteWithFullPath("/usr/bin/vi", {});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    shell.WriteChildInput(":q\r");
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    shell.Terminate();
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Inactive));
}

TEST_CASE(PREFIX "Launch=>Exit via output (Bash)")
{
    AtomicHolder<std::string> buffer_dump;
    Terminal terminal(20, 3);

    ShellTask shell;
    shell.ResizeWindow(20, 3);
    SECTION("bash")
    {
        shell.SetShellPath("/bin/bash");
        shell.SetEnvVar("PS1", "Hello=>");
        shell.AddCustomShellArgument("bash");
        shell.AddCustomShellArgument("--norc");
    }
    SECTION("zsh")
    {
        shell.SetShellPath("/bin/zsh");
        shell.SetEnvVar("PS1", "Hello=>");
        shell.AddCustomShellArgument("zsh");
        shell.AddCustomShellArgument("-f");
    }
    SECTION("csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    SECTION("tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    const auto type = shell.GetShellType();
    terminal.SetOnOutput([&](const std::span<const std::byte> _bytes) {
        shell.WriteChildInput(std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
    });
    shell.SetOnChildOutput([&](const std::span<const std::byte> _data) {
        terminal.Feed(_data);
        buffer_dump.store(terminal.DumpActiveScreenAsASCII());
    });
    REQUIRE(shell.Launch(CommonPaths::AppTemporaryDirectory()));

    if( type == ShellTask::ShellType::TCSH ) {
        shell.WriteChildInput("set prompt='Hello=>'\rclear\r");
    }

    const std::string expected = "Hello=>             "
                                 "                    "
                                 "                    ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected));

    shell.WriteChildInput("exit\r");
    std::unordered_map<ShellTask::ShellType, std::string> expected2;
    expected2[ShellTask::ShellType::Bash] = "Hello=>exit         "
                                            "exit                "
                                            "                    ";
    expected2[ShellTask::ShellType::TCSH] = expected2[ShellTask::ShellType::Bash];
    expected2[ShellTask::ShellType::ZSH] = "Hello=>exit         "
                                           "                    "
                                           "                    ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected2[type]));
}

TEST_CASE(PREFIX "ChDir(), verify via output and cwd prompt (Bash)")
{
    const TempTestDir dir;
    const auto dir2 = dir.directory / "Therion" / "";
    const auto dir3 = dir.directory / "Blackmore's Night" / "";
    const auto dir4 = dir.directory / U"Сектор Газа" / "";
    const auto dir5 = dir.directory / U"😀🍻" / "";
    for( const auto &d : {dir2, dir3, dir4, dir5} )
        std::filesystem::create_directory(d);

    AtomicHolder<std::string> buffer_dump;
    AtomicHolder<std::filesystem::path> cwd;
    Terminal terminal(20, 5);

    ShellTask shell;
    shell.ResizeWindow(20, 5);
    SECTION("bash")
    {
        shell.SetShellPath("/bin/bash");
        shell.SetEnvVar("PS1", ">");
        shell.AddCustomShellArgument("bash");
        shell.AddCustomShellArgument("--norc");
    }
    SECTION("zsh")
    {
        shell.SetShellPath("/bin/zsh");
        shell.SetEnvVar("PS1", ">");
        shell.AddCustomShellArgument("zsh");
        shell.AddCustomShellArgument("-f");
    }
    SECTION("csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    SECTION("tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    const auto type = shell.GetShellType();
    terminal.SetOnOutput([&](const std::span<const std::byte> _bytes) {
        shell.WriteChildInput(std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
    });
    shell.SetOnChildOutput([&](const std::span<const std::byte> _data) {
        terminal.Feed(_data);
        buffer_dump.store(terminal.DumpActiveScreenAsASCII());
    });
    shell.SetOnPwdPrompt([&](const std::string_view _cwd, bool) { cwd.store(_cwd); });
    REQUIRE(shell.Launch(dir.directory));

    if( type == ShellTask::ShellType::TCSH ) {
        shell.WriteChildInput("set prompt='>'\rclear\r");
    }

    const std::string expected1 = ">                   "
                                  "                    "
                                  "                    "
                                  "                    "
                                  "                    ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected1));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));

    shell.ChDir(dir2);
    const std::string expected2 = ">                   "
                                  ">                   "
                                  "                    "
                                  "                    "
                                  "                    ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected2));
    REQUIRE(cwd.wait_to_become(5s, dir2));

    shell.ChDir(dir3);
    const std::string expected3 = ">                   "
                                  ">                   "
                                  ">                   "
                                  "                    "
                                  "                    ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected3));
    REQUIRE(cwd.wait_to_become(5s, dir3));

    shell.ChDir(dir4);
    const std::string expected4 = ">                   "
                                  ">                   "
                                  ">                   "
                                  ">                   "
                                  "                    ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected4));
    REQUIRE(cwd.wait_to_become(5s, dir4));

    shell.ChDir(dir5);
    const std::string expected5 = ">                   "
                                  ">                   "
                                  ">                   "
                                  ">                   "
                                  ">                   ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected5));
    REQUIRE(cwd.wait_to_become(5s, dir5));
}

TEST_CASE(PREFIX "Launch an invalid shell")
{
    SECTION("Looks like Bash")
    {
        ShellTask shell;
        shell.SetShellPath("/bin/blah/bash");
        CHECK(shell.Launch(CommonPaths::AppTemporaryDirectory()) == false);
        CHECK(shell.State() == ShellTask::TaskState::Inactive);
    }
    SECTION("Just nonsense")
    {
        ShellTask shell;
        shell.SetShellPath("/blah/blah/blah");
        CHECK(shell.Launch(CommonPaths::AppTemporaryDirectory()) == false);
        CHECK(shell.State() == ShellTask::TaskState::Inactive);
    }
}

TEST_CASE(PREFIX "CWD prompt response")
{
    const TempTestDir dir;
    AtomicHolder<ShellTask::TaskState> shell_state;
    ShellTask shell;
    shell_state.value = shell.State();
    shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });
    AtomicHolder<std::filesystem::path> cwd;
    shell.SetOnPwdPrompt([&](const std::string_view _cwd, bool) { cwd.store(_cwd); });
    REQUIRE(shell.State() == TaskState::Inactive);
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    SECTION("/bin/csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));

    const char *new_dir1 = "foo";
    shell.ExecuteWithFullPath("/bin/mkdir", std::vector<std::string>{new_dir1});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));
    shell.ExecuteWithFullPath("cd", std::vector<std::string>{new_dir1});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory / new_dir1 / ""));
    shell.ExecuteWithFullPath("cd", std::vector<std::string>{".."});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));

    const char *new_dir2 = reinterpret_cast<const char *>(u8"привет");
    shell.ExecuteWithFullPath("/bin/mkdir", std::vector<std::string>{new_dir2});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));
    shell.ExecuteWithFullPath("cd", std::vector<std::string>{new_dir2});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory / new_dir2 / ""));
    shell.ExecuteWithFullPath("cd", std::vector<std::string>{".."});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));

    const char *new_dir3 = reinterpret_cast<const char *>(u8"привет, мир!");
    shell.ExecuteWithFullPath("/bin/mkdir", std::vector<std::string>{new_dir3});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));
    shell.ExecuteWithFullPath("cd", std::vector<std::string>{new_dir3});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory / new_dir3 / ""));
    shell.ExecuteWithFullPath("cd", std::vector<std::string>{".."});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));

    // skipping emoji test for now, as CSH/TCSH requires escaping emojis as e.g. '\U+1F37B', i.e.
    // EscapeShellFeed should ideally become shell-type-aware AND to properly parse its input
    // unicode-wise. that really sucks.
}

TEST_CASE(PREFIX "CWD prompt response - changed/same")
{
    const TempTestDir dir;
    ShellTask shell;
    QueuedAtomicHolder<std::pair<std::filesystem::path, bool>> cwd;
    shell.SetOnPwdPrompt([&](const std::string_view _cwd, bool _changed) { cwd.store({_cwd, _changed}); });
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    SECTION("/bin/csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(cwd.wait_to_become(5s, {dir.directory, false}));

    shell.ExecuteWithFullPath("cd", std::vector<std::string>{"."});
    REQUIRE(cwd.wait_to_become(5s, {dir.directory, false}));

    shell.ExecuteWithFullPath("cd", std::vector<std::string>{"/"});
    REQUIRE(cwd.wait_to_become(5s, {"/", true}));

    shell.ExecuteWithFullPath("cd", std::vector<std::string>{"/"});
    REQUIRE(cwd.wait_to_become(5s, {"/", false}));
}

TEST_CASE(PREFIX "Test basics (legacy stuff)", "[.legacy]")
{
    const TempTestDir dir;
    const auto dir2 = dir.directory / "Test" / "";
    std::filesystem::create_directory(dir2);

    QueuedAtomicHolder<ShellTask::TaskState> shell_state;
    AtomicHolder<std::filesystem::path> cwd;
    ShellTask shell;
    shell_state.store(shell.State());
    shell_state.strict(false);
    shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });
    shell.SetOnPwdPrompt([&](const std::string_view _cwd, bool) { cwd.store(_cwd); });
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    SECTION("/bin/csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    shell.ResizeWindow(100, 100);
    REQUIRE(shell.Launch(dir.directory));

    // check cwd
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(shell.CWD() == dir.directory.generic_string());

    // the only task is running is shell itself, and is not returned by ChildrenList
    // though __in the process of bash initialization__ it can temporary spawn subprocesses
    REQUIRE(WaitChildrenListToBecome(shell, {}, 5s, 1ms));

    // test executing binaries within a shell
    shell.ExecuteWithFullPath("/usr/bin/top", {});
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(WaitChildrenListToBecome(shell, {"top"}, 5s, 1ms));

    // simulates user press Q to quit top
    shell.WriteChildInput("q");
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    REQUIRE(WaitChildrenListToBecome(shell, {}, 5s, 1ms));

    // check chdir
    shell.ChDir(dir2);
    REQUIRE(cwd.wait_to_become(5s, dir2));
    REQUIRE(shell.CWD() == dir2.generic_string());

    // test chdir in the middle of some typing
    shell.WriteChildInput("ls ");
    shell.ChDir(dir.directory);
    REQUIRE(cwd.wait_to_become(5s, dir.directory));
    REQUIRE(shell.CWD() == dir.directory.generic_string());

    // check internal program state
    shell.WriteChildInput("top\r");
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramInternal));
    REQUIRE(WaitChildrenListToBecome(shell, {"top"}, 5s, 1ms));

    // check termination
    shell.Terminate();
    REQUIRE(shell.ChildrenList().empty());
    REQUIRE(shell.State() == ShellTask::TaskState::Inactive);

    // check execution with short path in different directory
    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
    shell.Execute("top", "/usr/bin/", nullptr);
    REQUIRE(shell_state.wait_to_become(5s, TaskState::ProgramExternal));
    REQUIRE(WaitChildrenListToBecome(shell, {"top"}, 5s, 1ms));

    shell.Terminate();
    REQUIRE(shell.ChildrenList().empty());
}

TEST_CASE(PREFIX "Test vim interaction via output")
{
    const TempTestDir dir;
    std::filesystem::remove(dir.directory / ".vim_test.swp");

    AtomicHolder<std::string> buffer_dump;
    Terminal terminal(40, 10);

    ShellTask shell;
    shell.ResizeWindow(40, 10);
    SECTION("bash")
    {
        shell.SetShellPath("/bin/bash");
        shell.SetEnvVar("PS1", ">");
        shell.AddCustomShellArgument("bash");
        shell.AddCustomShellArgument("--norc");
    }
    SECTION("zsh")
    {
        shell.SetShellPath("/bin/zsh");
        shell.SetEnvVar("PS1", ">");
        shell.AddCustomShellArgument("zsh");
        shell.AddCustomShellArgument("-f");
    }
    SECTION("csh")
    {
        shell.SetShellPath("/bin/csh");
    }
    SECTION("tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    terminal.SetOnOutput([&](const std::span<const std::byte> _bytes) {
        shell.WriteChildInput(std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
    });
    shell.SetOnChildOutput([&](const std::span<const std::byte> _data) {
        terminal.Feed(_data);
        buffer_dump.store(terminal.DumpActiveScreenAsASCII());
    });
    REQUIRE(shell.Launch(dir.directory));

    if( shell.GetShellType() == ShellTask::ShellType::TCSH ) {
        shell.WriteChildInput("set prompt='>'\rclear\r");
    }

    shell.WriteChildInput("vim vim_test\r"); // vim vim_test Return
    const auto expected1 = "                                        "
                           "~                                       "
                           "~                                       "
                           "~                                       "
                           "~                                       "
                           "~                                       "
                           "~                                       "
                           "~                                       "
                           "~                                       "
                           "\"vim_test\" [New]                        ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected1));

    shell.WriteChildInput("i1\r2\r3\r4\r5\r\eOA\eOA\r"); // i 1 Return 2 Return 3 Return 4 Return 5
                                                         // Return Up Up Return
    const auto expected2 = "1                                       "
                           "2                                       "
                           "3                                       "
                           "                                        "
                           "4                                       "
                           "5                                       "
                           "                                        "
                           "~                                       "
                           "~                                       "
                           "-- INSERT --                            ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected2));

    shell.WriteChildInput("\x1b:q!\r"); // Esc : q ! Return
    const auto expected3 = ">vim vim_test                           "
                           ">                                       "
                           "                                        "
                           "                                        "
                           "                                        "
                           "                                        "
                           "                                        "
                           "                                        "
                           "                                        "
                           "                                        ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected3));
}

// this is a torture test to verify assumptions about synchronization under load.
TEST_CASE(PREFIX "Test multiple shells in parallel via output")
{
    const TempTestDir dir;
    constexpr size_t number = 10; // just casually spawn 10 shells, not a big deal...

    struct Context {
        AtomicHolder<std::string> buffer_dump;
        AtomicHolder<ShellTask::TaskState> shell_state;
        Terminal terminal{20, 5};
        ShellTask shell;
    };
    std::array<Context, number> shells;

    SECTION("bash")
    {
        INFO("Running a bash shell");
        for( auto &ctx : shells ) {
            ctx.shell.SetShellPath("/bin/bash");
            ctx.shell.SetEnvVar("PS1", ">");
            ctx.shell.AddCustomShellArgument("bash");
            ctx.shell.AddCustomShellArgument("--norc");
        }
    }
    SECTION("zsh")
    {
        INFO("Running a zsh shell");
        for( auto &ctx : shells ) {
            ctx.shell.SetShellPath("/bin/zsh");
            ctx.shell.SetEnvVar("PS1", ">");
            ctx.shell.AddCustomShellArgument("zsh");
            ctx.shell.AddCustomShellArgument("-f");
        }
    }
    SECTION("csh")
    {
        INFO("Running a csh shell");
        for( auto &ctx : shells ) {
            ctx.shell.SetShellPath("/bin/csh");
        }
    }
    SECTION("tcsh")
    {
        INFO("Running a tcsh shell");
        for( auto &ctx : shells ) {
            ctx.shell.SetShellPath("/bin/tcsh");
        }
    }
    for( auto &ctx : shells ) {
        ctx.shell.ResizeWindow(20, 5);
        ctx.terminal.SetOnOutput([&](const std::span<const std::byte> _bytes) {
            ctx.shell.WriteChildInput(std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
        });
        ctx.shell.SetOnChildOutput([&](const std::span<const std::byte> _data) {
            ctx.terminal.Feed(_data);
            ctx.buffer_dump.store(ctx.terminal.DumpActiveScreenAsASCII());
        });
        ctx.shell.SetOnStateChange([&](ShellTask::TaskState _new_state) { ctx.shell_state.store(_new_state); });
        REQUIRE(ctx.shell.Launch(dir.directory));

        if( ctx.shell.GetShellType() == ShellTask::ShellType::TCSH )
            ctx.shell.WriteChildInput("set prompt='>'\rclear\r");
    }

    // Ten shells starting at once can take a while to reach their prompt on a loaded CI runner,
    // and the original 5s budget made this test flaky (a nightly run once failed on shell #2).
    constexpr auto startup_timeout = 30s;
    constexpr auto echo_timeout = 20s;

    // wait until each shell wakes up
    for( size_t i = 0; i != number; ++i ) {
        const std::string expected = ">                   "
                                     "                    "
                                     "                    "
                                     "                    "
                                     "                    ";
        if( const bool arrived = shells[i].buffer_dump.wait_to_become(startup_timeout, expected); !arrived ) {
            FAIL(fmt::format("Shell {} didn't arrive in time, current state: {}", i, shells[i].buffer_dump.value));
        }
    }

    // write the shell number to each shell
    for( size_t i = 0; i != number; ++i ) {
        const std::string msg = "Hi," + std::to_string(i);
        shells[i].shell.WriteChildInput(msg);
    }

    // wait until each shell dispays it
    for( size_t i = 0; i != number; ++i ) {
        const std::string msg = "Hi," + std::to_string(i);
        std::string line = ">                   ";
        line.replace(1, msg.size(), msg);
        const std::string expected = line + "                    "
                                            "                    "
                                            "                    "
                                            "                    ";
        if( const bool arrived = shells[i].buffer_dump.wait_to_become(echo_timeout, expected); !arrived ) {
            FAIL(fmt::format("Shell {} didn't arrive in time, current state: {}", i, shells[i].buffer_dump.value));
        }
    }

    // now tell all the shell to bugger off
    for( auto &ctx : shells )
        ctx.shell.Terminate();

    // and wait until there were none
    for( auto &ctx : shells )
        REQUIRE(ctx.shell_state.wait_to_become(5s, TaskState::Inactive));
}

TEST_CASE(PREFIX "doesn't keep external cwd change commands in history")
{
    AtomicHolder<std::string> buffer_dump;
    Terminal terminal(20, 6);

    ShellTask shell;
    shell.ResizeWindow(20, 6);
    SECTION("bash")
    {
        shell.SetShellPath("/bin/bash");
        shell.SetEnvVar("PS1", ">");
        shell.AddCustomShellArgument("bash");
        shell.AddCustomShellArgument("--norc");
    }
    SECTION("zsh")
    {
        shell.SetShellPath("/bin/zsh");
        shell.SetEnvVar("PS1", ">");
        shell.AddCustomShellArgument("zsh");
        shell.AddCustomShellArgument("-f");
    }
    // [t]csh is out of equation - no such option exists (?)
    terminal.SetOnOutput([&](const std::span<const std::byte> _bytes) {
        shell.WriteChildInput(std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
    });
    shell.SetOnChildOutput([&](const std::span<const std::byte> _data) {
        terminal.Feed(_data);
        buffer_dump.store(terminal.DumpActiveScreenAsASCII());
    });
    REQUIRE(shell.Launch("/bin"));

    shell.WriteChildInput("echo 123\r");
    const std::string expected1 = ">echo 123           "
                                  "123                 "
                                  ">                   "
                                  "                    "
                                  "                    "
                                  "                    ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected1));

    shell.ChDir("/");
    const std::string expected2 = ">echo 123           "
                                  "123                 "
                                  ">                   "
                                  ">                   "
                                  "                    "
                                  "                    ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected2));

    shell.WriteChildInput("echo 456\r");
    const std::string expected3 = ">echo 123           "
                                  "123                 "
                                  ">                   "
                                  ">echo 456           "
                                  "456                 "
                                  ">                   ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected3));

    shell.WriteChildInput("\e[A");
    const std::string expected4 = ">echo 123           "
                                  "123                 "
                                  ">                   "
                                  ">echo 456           "
                                  "456                 "
                                  ">echo 456           ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected4));

    shell.WriteChildInput("\e[A");
    const std::string expected5 = ">echo 123           "
                                  "123                 "
                                  ">                   "
                                  ">echo 456           "
                                  "456                 "
                                  ">echo 123           ";
    REQUIRE(buffer_dump.wait_to_become_with_runloop(5s, 1ms, expected5));
}

TEST_CASE(PREFIX "Launches when shell is a symlink to a real binary")
{
    const TempTestDir dir;
    const auto basedir = dir.directory;
    ShellTask shell;

    std::filesystem::path rel_path;
    size_t depth = std::count(basedir.native().begin(), basedir.native().end(), '/');
    while( depth-- > 0 )
        rel_path /= "../";

    std::filesystem::path shell_path;
    SECTION("/bin/bash")
    {
        SECTION("Symlink has an absolute path")
        {
            std::filesystem::create_symlink("/bin/bash", shell_path = basedir / "bash");
        }
        SECTION("Symlink has a relative path")
        {
            std::filesystem::create_symlink(rel_path / "bin/bash", shell_path = basedir / "bash");
        }
    }
    SECTION("/bin/zsh")
    {
        SECTION("Symlink has an absolute path")
        {
            std::filesystem::create_symlink("/bin/zsh", shell_path = basedir / "zsh");
        }
        SECTION("Symlink has a relative path")
        {
            std::filesystem::create_symlink(rel_path / "bin/zsh", shell_path = basedir / "zsh");
        }
    }
    SECTION("/bin/tcsh")
    {
        SECTION("Symlink has an absolute path")
        {
            std::filesystem::create_symlink("/bin/tcsh", shell_path = basedir / "tcsh");
        }
        SECTION("Symlink has a relative path")
        {
            std::filesystem::create_symlink(rel_path / "bin/tcsh", shell_path = basedir / "tcsh");
        }
    }
    SECTION("/bin/csh")
    {
        SECTION("Symlink has an absolute path")
        {
            std::filesystem::create_symlink("/bin/csh", shell_path = basedir / "csh");
        }
        SECTION("Symlink has a relative path")
        {
            std::filesystem::create_symlink(rel_path / "bin/csh", shell_path = basedir / "csh");
        }
    }
    shell.SetShellPath(shell_path);
    REQUIRE(shell.Launch(CommonPaths::AppTemporaryDirectory()) == true);
    REQUIRE(shell.State() == ShellTask::TaskState::Shell);
}

TEST_CASE(PREFIX "ChildrenList()")
{
    SECTION("Check the support for nested children")
    {
        QueuedAtomicHolder<ShellTask::TaskState> shell_state;
        ShellTask shell;
        shell_state.store(shell.State());
        shell_state.strict(false);
        shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });
        shell.SetShellPath("/bin/bash");
        REQUIRE(shell.Launch("/"));
        REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
        REQUIRE(WaitChildrenListToBecome(shell, {}, 5s, 1ms));
        shell.WriteChildInput("/bin/zsh\r");
        REQUIRE(WaitChildrenListToBecome(shell, {"zsh"}, 5s, 1ms));
        shell.WriteChildInput("/bin/bash\r");
        REQUIRE(WaitChildrenListToBecome(shell, {"zsh", "bash"}, 5s, 1ms));
        shell.WriteChildInput("/bin/zsh\r");
        REQUIRE(WaitChildrenListToBecome(shell, {"zsh", "bash", "zsh"}, 5s, 1ms));
        shell.WriteChildInput("exit\r");
        REQUIRE(WaitChildrenListToBecome(shell, {"zsh", "bash"}, 5s, 1ms));
        shell.WriteChildInput("exit\r");
        REQUIRE(WaitChildrenListToBecome(shell, {"zsh"}, 5s, 1ms));
        shell.WriteChildInput("exit\r");
        REQUIRE(WaitChildrenListToBecome(shell, {}, 5s, 1ms));
    }
    SECTION("Supports getting children names longer than MAXCOMLEN=16 characters")
    {
        // This test creates an executable that sleeps for 10 seconds and runs it as a terminal's subprocess.
        // The reason for this moronic idea is that I wasn't able to figure out a way of getting a binary image with a
        // long name. Copying and renaming a default stuff like /bin/sleep no longer works on macOS :-(
        const TempTestDir dir;
        const auto basedir = dir.directory;
        std::ofstream(basedir / "a.c") << "#include <unistd.h> \n int main() { sleep(10); }";
        REQUIRE(system(fmt::format("cd {} && clang a.c -o an_executable_with_a_very_long_name", basedir).c_str()) == 0);

        QueuedAtomicHolder<ShellTask::TaskState> shell_state;
        ShellTask shell;
        shell_state.store(shell.State());
        shell_state.strict(false);
        shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });
        shell.SetShellPath("/bin/bash");
        REQUIRE(shell.Launch(basedir));
        REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));
        REQUIRE(WaitChildrenListToBecome(shell, {}, 5s, 1ms));
        shell.WriteChildInput("/bin/zsh\r");
        REQUIRE(WaitChildrenListToBecome(shell, {"zsh"}, 5s, 1ms));
        shell.WriteChildInput("./an_executable_with_a_very_long_name\r");
        REQUIRE(WaitChildrenListToBecome(shell, {"zsh", "an_executable_with_a_very_long_name"}, 5s, 1ms));
    }
}

TEST_CASE(PREFIX "Closes all file descriptors used by terminal")
{
    const std::vector<int> orig_fds = GetAllFileDescriptors();

    ShellTask shell;
    QueuedAtomicHolder<ShellTask::TaskState> shell_state(shell.State());
    REQUIRE(shell.State() == TaskState::Inactive);

    shell.SetOnStateChange([&shell_state](ShellTask::TaskState _new_state) { shell_state.store(_new_state); });

    REQUIRE(shell.Launch(CommonPaths::AppTemporaryDirectory()));
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Shell));

    const std::vector<int> tmp_fds = GetAllFileDescriptors();
    CHECK(tmp_fds.size() > orig_fds.size());

    shell.Terminate();
    REQUIRE(shell_state.wait_to_become(5s, TaskState::Inactive));

    const std::vector<int> final_fds = GetAllFileDescriptors();
    CHECK(final_fds == orig_fds);
}

TEST_CASE(PREFIX "Doesn't allow double-launch")
{
    ShellTask shell;
    REQUIRE(shell.Launch(CommonPaths::AppTemporaryDirectory()));
    CHECK_THROWS_AS(shell.Launch(CommonPaths::AppTemporaryDirectory()), std::logic_error);
}

TEST_CASE(PREFIX "ChDir respects literal square-bracketed directory despite glob expansion")
{
    const TempTestDir dir;
    ShellTask shell;
    QueuedAtomicHolder<std::pair<std::filesystem::path, bool>> cwd;
    shell.SetOnPwdPrompt([&](const std::string_view _cwd, bool _changed) { cwd.store({_cwd, _changed}); });

    const auto bracketedDir = dir.directory / "a[bc]d" / "";
    std::filesystem::create_directory(bracketedDir);

    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    SECTION("/bin/csh")
    {
        shell.SetShellPath("/bin/csh");
    }

    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(cwd.wait_to_become(5s, {dir.directory, false}));
    REQUIRE(shell.CWD() == dir.directory.generic_string());

    shell.ChDir(bracketedDir);
    REQUIRE(cwd.wait_to_become(5s, {bracketedDir, true}));
    CHECK(shell.CWD() == bracketedDir.generic_string());
}

TEST_CASE(PREFIX "ExecuteWithFullPath changes directory when _at is specified")
{
    const TempTestDir dir;
    const auto sub1 = dir.directory / "sub1" / "";
    const auto sub2 = dir.directory / "sub2" / "";
    std::filesystem::create_directory(sub1);
    std::filesystem::create_directory(sub2);

    ShellTask shell;
    QueuedAtomicHolder<std::pair<std::filesystem::path, bool>> cwd;
    shell.SetOnPwdPrompt([&](const std::string_view _cwd, bool _changed) { cwd.store({_cwd, _changed}); });

    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }

    REQUIRE(shell.Launch(sub1));
    REQUIRE(cwd.wait_to_become(5s, {sub1, false}));

    shell.ExecuteWithFullPath("/usr/bin/true", {}, sub2);
    REQUIRE(cwd.wait_to_become(5s, {sub2, true}));
    CHECK(shell.CWD() == sub2.generic_string());
}

TEST_CASE(PREFIX "ChDir succeeds across symlinked path and many transitions")
{
    const TempTestDir dir;
    const auto real_sub = dir.directory / "real_sub" / "";
    const auto link_sub = dir.directory / "link_sub";
    std::filesystem::create_directory(real_sub);
    std::filesystem::create_directory_symlink(real_sub, link_sub);

    ShellTask shell;
    AtomicHolder<std::filesystem::path> cwd;
    shell.SetOnPwdPrompt([&](const std::string_view _cwd, bool) { cwd.store(_cwd); });
    shell.SetShellPath("/bin/zsh");
    shell.AddCustomShellArgument("zsh");
    shell.AddCustomShellArgument("-f");

    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(cwd.wait_to_become(5s, dir.directory));

    // Symlinked directory must not wedge temporary_suppressed
    shell.ChDir(link_sub);
    REQUIRE(cwd.wait_to_become(5s, link_sub / ""));

    // Many consecutive transitions (> 20)
    for( int i = 0; i < 25; ++i ) {
        const auto target = (i % 2 == 0) ? dir.directory : real_sub;
        shell.ChDir(target);
        REQUIRE(cwd.wait_to_become(5s, target));
    }
}

// Keeps a shell away from the user's startup files, histories and readline settings.
static void IsolateShell(ShellTask &_shell, const TempTestDir &_dir)
{
    _shell.SetEnvVar("HOME", _dir.directory.native());
    _shell.SetEnvVar("ZDOTDIR", _dir.directory.native());
    _shell.SetEnvVar("HISTFILE", (_dir.directory / "history").native());
    _shell.SetEnvVar("INPUTRC", "/dev/null");
}

static bool WaitFor(const std::function<bool()> &_condition, std::chrono::nanoseconds _deadline);

TEST_CASE(PREFIX "rejects a fish shell and can then start a supported shell")
{
    const TempTestDir dir;
    std::atomic_int prompts = 0;
    ShellTask shell;
    IsolateShell(shell, dir);
    shell.SetOnPwdPrompt([&](std::string_view, bool) { ++prompts; });
    shell.SetShellPath("/opt/homebrew/bin/fish");
    CHECK(shell.GetShellType() == ShellTask::ShellType::Unknown);
    CHECK_FALSE(shell.Launch(dir.directory));
    CHECK(shell.State() == TaskState::Inactive);
    CHECK(prompts == 0);

    shell.SetShellPath("/bin/zsh");
    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(WaitFor([&] { return prompts == 1; }, 5s));
    CHECK(shell.GetShellType() == ShellTask::ShellType::ZSH);
}

TEST_CASE(PREFIX "can reopen a terminal while its exited shell is being cleaned up")
{
    const TempTestDir dir;
    std::promise<void> exited;
    std::promise<void> release_cleanup;
    auto cleanup_signal = release_cleanup.get_future();
    std::atomic_int prompts = 0;
    ShellTask shell;
    IsolateShell(shell, dir);
    shell.SetShellPath("/bin/bash");
    shell.SetOnStateChange([&](TaskState _state) {
        if( _state == TaskState::Dead ) {
            exited.set_value();
            cleanup_signal.wait_for(5s);
        }
    });
    shell.SetOnPwdPrompt([&](std::string_view, bool) { ++prompts; });
    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(WaitFor([&] { return prompts == 1; }, 5s));
    shell.WriteChildInput("exit\r");
    REQUIRE(exited.get_future().wait_for(5s) == std::future_status::ready);
    CHECK(shell.State() == TaskState::Dead);
    auto reopen = std::async(std::launch::async, [&] { return shell.Launch(dir.directory); });
    const auto status = reopen.wait_for(50ms);
    release_cleanup.set_value();
    CHECK(status == std::future_status::timeout); // reuse waits for the old I/O cleanup
    REQUIRE(reopen.get());
    REQUIRE(WaitFor([&] { return prompts == 2; }, 5s));
    shell.SetOnStateChange({});
    shell.SetOnPwdPrompt({});
}

TEST_CASE(PREFIX "IsCurrentWD() compares folders, not paths")
{
    // A shell started through a symlink reports the folder behind it, like one started in /tmp reports /private/tmp.
    const TempTestDir dir;
    const auto real = std::filesystem::canonical(dir.directory) / "real";
    const auto link = dir.directory / "link";
    std::filesystem::create_directory(real);
    std::filesystem::create_directory_symlink(real, link);
    ShellTask shell;
    IsolateShell(shell, dir);
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    AtomicHolder<std::filesystem::path> cwd;
    shell.SetOnPwdPrompt([&](const std::string_view _cwd, bool) { cwd.store(_cwd); });
    REQUIRE(shell.Launch(link));
    REQUIRE(cwd.wait_to_become(5s, real / ""));
    CHECK(shell.CWD() != (link / "").native()); // comparing the paths would say "another folder"
    CHECK(shell.IsCurrentWD(link.native()));
    CHECK(shell.IsCurrentWD((link / "").native()));
    CHECK(shell.IsCurrentWD(real.native()));
    CHECK(!shell.IsCurrentWD(dir.directory.native()));
    shell.Terminate();
}

static bool WaitIdlePromptToBecome(const ShellTask &_shell, bool _expected, std::chrono::nanoseconds _deadline)
{
    const auto deadline = nc::base::machtime() + _deadline;
    while( true ) {
        if( _shell.IsAtIdlePrompt() == _expected )
            return true;
        if( nc::base::machtime() >= deadline )
            return false;
        std::this_thread::sleep_for(5ms);
    }
}

// True if IsAtIdlePrompt() gives _expected all the time for _duration. Waiting for a change is not enough: right
// after fork() a child is in its parent's process group for a moment, which makes the shell look busy.
static bool IdlePromptStays(const ShellTask &_shell, bool _expected, std::chrono::nanoseconds _duration)
{
    const auto end = nc::base::machtime() + _duration;
    while( nc::base::machtime() < end ) {
        if( _shell.IsAtIdlePrompt() != _expected )
            return false;
        std::this_thread::sleep_for(5ms);
    }
    return true;
}

static bool WaitFor(const std::function<bool()> &_condition, std::chrono::nanoseconds _deadline)
{
    const auto deadline = nc::base::machtime() + _deadline;
    while( !_condition() ) {
        if( nc::base::machtime() >= deadline )
            return false;
        std::this_thread::sleep_for(5ms);
    }
    return true;
}

// Waits until the shell has been idle at its prompt for a moment. tcsh reports its prompt from its prompt hook before
// the hook starts dd to wait for the answer, so a single idle reading may come just before dd runs.
static bool WaitIdlePromptToSettle(const ShellTask &_shell)
{
    return WaitFor([&] { return _shell.IsAtIdlePrompt() && IdlePromptStays(_shell, true, 100ms); }, 5s);
}

// The number of zombies in the process group, or -1 if the system can't tell.
static int ZombiesInProcessGroup(pid_t _pgid)
{
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PGRP, _pgid};
    size_t size = 0;
    if( sysctl(mib, 4, nullptr, &size, nullptr, 0) != 0 )
        return -1;
    std::vector<kinfo_proc> procs((size / sizeof(kinfo_proc)) + 8);
    size = procs.size() * sizeof(kinfo_proc);
    if( sysctl(mib, 4, procs.data(), &size, nullptr, 0) != 0 )
        return -1;
    procs.resize(size / sizeof(kinfo_proc));
    return static_cast<int>(
        std::ranges::count_if(procs, [](const kinfo_proc &_proc) { return _proc.kp_proc.p_stat == SZOMB; }));
}

TEST_CASE(PREFIX "IsAtIdlePrompt() sees programs in the foreground")
{
    const TempTestDir dir;
    ShellTask shell;
    IsolateShell(shell, dir);
    // bash and zsh get a prompt hook that runs after the one of ShellTask: it starts a program in the foreground or a
    // command substitution right after a prompt, when only the process group tells that the shell is busy.
    std::string hook;
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
        hook = " nc_hook() { if [ -e fg ]; then rm fg; sleep 1; fi; if [ -e sub ]; then rm sub; x=$(sleep 1); fi; }; "
               "PROMPT_COMMAND=\"$PROMPT_COMMAND; nc_hook\"\n";
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
        hook = " nc_hook() { if [ -e fg ]; then rm fg; sleep 1; fi; if [ -e sub ]; then rm sub; x=$(sleep 1); fi; }; "
               "precmd_functions+=(nc_hook)\n";
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    std::atomic_int prompts = 0;
    shell.SetOnPwdPrompt([&](std::string_view, bool) { ++prompts; });
    CHECK(!shell.IsAtIdlePrompt()); // not launched
    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(WaitIdlePromptToBecome(shell, true, 5s));
    const auto next_prompt = [&](int _after) { return WaitFor([&] { return prompts > _after; }, 5s); };

    // A program in the foreground.
    shell.WriteChildInput("sleep 1\n");
    CHECK(WaitIdlePromptToBecome(shell, false, 1s));
    CHECK(WaitIdlePromptToBecome(shell, true, 5s));

    if( !hook.empty() ) {
        int seen = prompts;
        shell.WriteChildInput(hook);
        REQUIRE(next_prompt(seen));
        REQUIRE(WaitIdlePromptToBecome(shell, true, 5s));

        // After the prompt: the program's process group owns the terminal.
        {
            const std::ofstream marker{dir.directory / "fg"};
        }
        seen = prompts;
        shell.WriteChildInput("\n");
        REQUIRE(next_prompt(seen));
        REQUIRE(shell.State() == TaskState::Shell);
        std::this_thread::sleep_for(300ms); // "sleep 1" has started
        CHECK(IdlePromptStays(shell, false, 300ms));
        CHECK(WaitIdlePromptToBecome(shell, true, 5s));

        // After the prompt: a command substitution runs in the shell's own process group, as programs started by the
        // line editor's key bindings do (e.g. fzf). The terminal still belongs to the shell, the other process tells.
        {
            const std::ofstream marker{dir.directory / "sub"};
        }
        seen = prompts;
        shell.WriteChildInput("\n");
        REQUIRE(next_prompt(seen));
        REQUIRE(shell.State() == TaskState::Shell);
        std::this_thread::sleep_for(300ms); // "sleep 1" has started
        CHECK(IdlePromptStays(shell, false, 300ms));
        CHECK(WaitIdlePromptToBecome(shell, true, 5s));
    }

    // A job in the background has a process group of its own: the shell waits at its prompt.
    shell.WriteChildInput("sleep 3 &\n");
    REQUIRE(WaitFor([&] { return !shell.ChildrenList().empty(); }, 2s));
    CHECK(WaitIdlePromptToSettle(shell));
    CHECK(IdlePromptStays(shell, true, 300ms));
    CHECK(!shell.ChildrenList().empty()); // still running

    // A zombie in the shell's process group: a background job's child joins the group and ends, and nobody reaps it
    // for a while. It can't read from the terminal, so the shell still waits at its prompt.
    const pid_t pgid = shell.ShellPID();
    shell.WriteChildInput(fmt::format("env NCPG={} /usr/bin/perl -e 'fork || do {{ setpgrp(0, $ENV{{NCPG}}) || die; "
                                      "exit 0 }}; sleep 3' &\n",
                                      pgid));
    REQUIRE(WaitFor([&] { return ZombiesInProcessGroup(pgid) > 0; }, 3s));
    CHECK(WaitIdlePromptToSettle(shell));
    CHECK(IdlePromptStays(shell, true, 300ms));
    CHECK(ZombiesInProcessGroup(pgid) > 0); // still there

    // Changing the folder is not idle until its prompt arrives.
    std::filesystem::create_directory(dir.directory / "sub dir");
    shell.ChDir(dir.directory / "sub dir");
    CHECK(!shell.IsAtIdlePrompt());
    CHECK(WaitIdlePromptToBecome(shell, true, 5s));

    shell.Terminate();
    CHECK(!shell.IsAtIdlePrompt());
}

TEST_CASE(PREFIX "WriteCommandAtIdlePrompt() types a line only into a shell idle at its prompt")
{
    const TempTestDir dir;
    ShellTask shell;
    IsolateShell(shell, dir);
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    using CommandResult = ShellTask::CommandResult;
    std::atomic_int prompts = 0;
    shell.SetOnPwdPrompt([&](std::string_view, bool) { ++prompts; });
    const auto next_prompt = [&](int _after) { return WaitFor([&] { return prompts > _after; }, 5s); };
    // The observer is told after the task's lock is released: asking the task from it doesn't deadlock.
    std::atomic_int external = 0;
    shell.SetOnStateChange([&](TaskState _state) {
        if( _state == TaskState::ProgramExternal ) {
            [[maybe_unused]] const bool idle = shell.IsAtIdlePrompt();
            ++external;
        }
    });
    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(WaitIdlePromptToSettle(shell));

    // The line runs in the shell.
    int seen = prompts;
    REQUIRE(shell.WriteCommandAtIdlePrompt("touch made\n") == CommandResult::Sent);
    CHECK(external == 1);
    REQUIRE(next_prompt(seen));
    CHECK(std::filesystem::exists(dir.directory / "made"));

    // Not while a program runs.
    REQUIRE(WaitIdlePromptToSettle(shell));
    seen = prompts;
    REQUIRE(shell.WriteCommandAtIdlePrompt("sleep 1\n") == CommandResult::Sent);
    CHECK(!shell.IsAtIdlePrompt());
    CHECK(shell.WriteCommandAtIdlePrompt("true\n") == CommandResult::Busy);
    REQUIRE(next_prompt(seen));

    // A key read by a program in the foreground, e.g. "q" quitting less, leaves nothing behind: the next prompt takes a
    // command.
    REQUIRE(WaitIdlePromptToSettle(shell));
    seen = prompts;
    REQUIRE(shell.WriteCommandAtIdlePrompt(
                "/bin/sh -c 'stty -icanon -echo min 1; head -c 1 >/dev/null; stty icanon echo'\n") ==
            CommandResult::Sent);
    REQUIRE(WaitFor([&] { return !shell.ChildrenList().empty(); }, 2s));
    std::this_thread::sleep_for(300ms); // stty has run
    shell.WriteChildInput("q");
    REQUIRE(next_prompt(seen));
    REQUIRE(WaitIdlePromptToSettle(shell));
    seen = prompts;
    CHECK(shell.WriteCommandAtIdlePrompt("touch after-key\n") == CommandResult::Sent);
    REQUIRE(next_prompt(seen));
    CHECK(std::filesystem::exists(dir.directory / "after-key"));

    // After ChDir() the command runs in the new folder.
    const auto sub = std::filesystem::canonical(dir.directory) / "sub dir";
    std::filesystem::create_directory(sub);
    shell.ChDir(sub);
    REQUIRE(WaitFor([&] { return shell.IsCurrentWD(sub.native()); }, 5s));
    REQUIRE(WaitIdlePromptToSettle(shell));
    seen = prompts;
    CHECK(shell.WriteCommandAtIdlePrompt("touch after-chdir\n") == CommandResult::Sent);
    REQUIRE(next_prompt(seen));
    CHECK(std::filesystem::exists(sub / "after-chdir"));

    // Return at an idle prompt, typed fast: the shell shows its next prompt and is idle again.
    for( int i = 0; i != 20; ++i ) {
        REQUIRE(WaitIdlePromptToSettle(shell));
        seen = prompts;
        shell.WriteChildInput("\r");
        REQUIRE(next_prompt(seen));
        REQUIRE(WaitIdlePromptToBecome(shell, true, 5s));
        CHECK(shell.State() == TaskState::Shell);
    }

    // A fast command never leaves the shell looking busy: its prompt can't overtake the state change.
    for( int i = 0; i != 20; ++i ) {
        REQUIRE(WaitIdlePromptToSettle(shell));
        REQUIRE(shell.WriteCommandAtIdlePrompt("true\n") == CommandResult::Sent);
    }
    CHECK(WaitIdlePromptToBecome(shell, true, 5s));
    CHECK(shell.State() == TaskState::Shell);

    CHECK(shell.WriteCommandAtIdlePrompt("true") == CommandResult::Failed); // not a whole line
    shell.Terminate();
    CHECK(shell.WriteCommandAtIdlePrompt("true\n") == CommandResult::Busy);
}

TEST_CASE(PREFIX "WriteCommandAtIdlePrompt() reports a line it couldn't write")
{
    const TempTestDir dir;
    ShellTask shell;
    IsolateShell(shell, dir);
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
    }
    SECTION("/bin/tcsh")
    {
        shell.SetShellPath("/bin/tcsh");
    }
    std::atomic_int external = 0;
    shell.SetOnStateChange([&](TaskState _state) {
        if( _state == TaskState::ProgramExternal )
            ++external;
    });
    const auto with_stopped_shell = [&](const auto &_check) {
        REQUIRE(shell.Launch(dir.directory));
        REQUIRE(WaitIdlePromptToSettle(shell));
        const pid_t pid = shell.ShellPID();
        REQUIRE(pid > 0);
        REQUIRE(kill(pid, SIGSTOP) == 0);
        {
            const auto resume = at_scope_end([pid] { kill(pid, SIGCONT); });
            REQUIRE(WaitFor(
                [pid] {
                    proc_bsdinfo info{};
                    constexpr int size = static_cast<int>(sizeof(info));
                    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status == SSTOP;
                },
                5s));
            _check();
        }
        shell.Terminate();
    };

    // With no consumer, the nonblocking write must stop before it reaches the newline. A partial line leaves Shell
    // idle.
    const std::string huge = std::string(256uz * 1024, 'x') + "\n";
    with_stopped_shell([&] {
        CHECK(shell.WriteCommandAtIdlePrompt(huge) == ShellTask::CommandResult::Failed);
        CHECK(shell.State() == TaskState::Shell);
        CHECK(external == 0);
    });

    // A partial write that queues a whole first line remains ProgramExternal until the shell reports its next prompt.
    with_stopped_shell([&] {
        CHECK(shell.WriteCommandAtIdlePrompt("true\n" + huge) == ShellTask::CommandResult::Failed);
        CHECK(shell.State() == TaskState::ProgramExternal);
        CHECK(external == 1);
    });
}

TEST_CASE(PREFIX "SingleTask::Terminate drains reader while child awaits input")
{
    const TempTestDir dir;
    const auto script_path = dir.directory / "wait_input.sh";
    {
        std::ofstream out(script_path);
        out << "#!/bin/sh\nprintf 'READY\\n'\nread line\nprintf 'ECHO:%s\\n' \"$line\"\n";
    }
    REQUIRE(chmod(script_path.c_str(), 0755) == 0);

    SingleTask task;
    Terminal term(80, 24);
    std::atomic<bool> child_died{false};
    task.SetOnChildOutput(
        [&](const void *_data, size_t _size) { term.Feed({static_cast<const std::byte *>(_data), _size}); });
    task.SetOnChildDied([&] { child_died.store(true, std::memory_order_release); });

    REQUIRE(task.Launch("/bin/sh", script_path.c_str(), 80, 24));
    REQUIRE(WaitFor([&] { return term.DumpActiveScreenAsASCII().contains("READY"); }, 5s));

    task.Terminate();
    CHECK_FALSE(child_died.load(std::memory_order_acquire));
}

TEST_CASE(PREFIX "SingleTask::Launch rejects empty binary path and supports ENOEXEC /bin/sh fallback")
{
    SingleTask invalid_task;
    CHECK_FALSE(invalid_task.Launch(nullptr, "", 80, 24));
    CHECK_FALSE(invalid_task.Launch("", "", 80, 24));

    // Executable script without a `#!` shebang triggers ENOEXEC from execve(), exercising /bin/sh fallback.
    const TempTestDir dir;
    const auto script_path = dir.directory / "no_shebang.sh";
    {
        std::ofstream out(script_path);
        out << "printf 'ENOEXEC_OK:%s\\n' \"$1\"\n";
    }
    REQUIRE(chmod(script_path.c_str(), 0755) == 0);

    SingleTask task;
    Terminal term(80, 24);
    std::atomic_bool died{false};
    task.SetOnChildOutput(
        [&](const void *_data, size_t _size) { term.Feed({static_cast<const std::byte *>(_data), _size}); });
    task.SetOnChildDied([&] { died.store(true, std::memory_order_release); });

    REQUIRE(task.Launch(script_path.c_str(), "arg42", 80, 24));
    REQUIRE(WaitFor([&] { return term.DumpActiveScreenAsASCII().contains("ENOEXEC_OK:arg42"); }, 5s));
    REQUIRE(WaitFor([&] { return died.load(std::memory_order_acquire); }, 5s));
}

TEST_CASE(PREFIX "Terminate kills a shell that ignores SIGTERM")
{
    const TempTestDir dir;
    ShellTask shell;
    IsolateShell(shell, dir);
    shell.SetShellPath("/bin/bash");
    shell.AddCustomShellArgument("bash");
    shell.AddCustomShellArgument("--norc");

    std::atomic_int prompts = 0;
    shell.SetOnPwdPrompt([&](std::string_view, bool) { ++prompts; });
    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(WaitFor([&] { return prompts >= 1; }, 5s));

    const int pid = shell.ShellPID();
    REQUIRE(pid > 0);

    const int before_trap = prompts.load();
    shell.WriteChildInput("trap '' TERM\n");
    REQUIRE(WaitFor([&] { return prompts > before_trap; }, 5s));

    // Terminate() must fall back to SIGKILL when SIGTERM is ignored and reap the process.
    shell.Terminate();
    CHECK(WaitUntilProcessDies(pid, 5s, 10ms));
}

TEST_CASE(PREFIX "ChDir returns true when accepted and false on no-op or invalid path")
{
    const TempTestDir dir;
    const auto sub = std::filesystem::canonical(dir.directory) / "sub";
    std::filesystem::create_directory(sub);

    ShellTask shell;
    IsolateShell(shell, dir);
    shell.SetShellPath("/bin/bash");
    shell.AddCustomShellArgument("bash");
    shell.AddCustomShellArgument("--norc");

    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(WaitIdlePromptToSettle(shell));

    // Same directory is a no-op -> returns false.
    CHECK_FALSE(shell.ChDir(dir.directory));
    // Non-existent directory -> returns false.
    CHECK_FALSE(shell.ChDir(dir.directory / "does_not_exist_12345"));
    // Unsafe control characters -> returns false.
    CHECK_FALSE(shell.ChDir(dir.directory / "bad\nname"));

    // Valid new directory -> returns true and marks task busy until prompt returns.
    // Pause the shell briefly so the in-flight second ChDir check is deterministic rather than racing a fast shell.
    const int pid = shell.ShellPID();
    REQUIRE(pid > 0);
    REQUIRE(kill(pid, SIGSTOP) == 0);
    {
        const auto resume = at_scope_end([pid] { kill(pid, SIGCONT); });
        REQUIRE(WaitFor(
            [pid] {
                proc_bsdinfo info{};
                constexpr int size = static_cast<int>(sizeof(info));
                return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status == SSTOP;
            },
            5s));
        CHECK(shell.ChDir(sub));
        // A second ChDir while the first is in flight must be rejected.
        CHECK_FALSE(shell.ChDir(dir.directory));
    }
    REQUIRE(WaitFor([&] { return shell.IsCurrentWD(sub.native()); }, 5s));
    REQUIRE(WaitIdlePromptToSettle(shell));
    shell.Terminate();
}

TEST_CASE(PREFIX "drains remaining PTY output before reporting shell death")
{
    const TempTestDir dir;
    const auto sync_fifo = dir.directory / "sync.fifo";
    const auto done_fifo = dir.directory / "done.fifo";
    REQUIRE(mkfifo(sync_fifo.c_str(), 0600) == 0);
    REQUIRE(mkfifo(done_fifo.c_str(), 0600) == 0);

    const int sync_fd = open(sync_fifo.c_str(), O_RDWR);
    REQUIRE(sync_fd >= 0);
    const auto close_sync = at_scope_end([sync_fd] { close(sync_fd); });

    const int done_fd = open(done_fifo.c_str(), O_RDONLY | O_NONBLOCK);
    REQUIRE(done_fd >= 0);
    const auto close_done = at_scope_end([done_fd] { close(done_fd); });

    std::mutex output_mutex;
    std::string output;
    bool phase1_triggered = false;
    std::promise<void> phase1_seen;
    auto phase1_future = phase1_seen.get_future();
    std::promise<void> release_io_queue;
    auto release_future = release_io_queue.get_future();
    std::atomic_bool released{false};
    bool death_recorded = false;
    std::string output_at_death;
    std::atomic_int prompts = 0;

    auto release = [&] {
        if( !released.exchange(true, std::memory_order_acq_rel) )
            release_io_queue.set_value();
    };

    ShellTask shell;
    // Release io_queue before ~ShellTask() waits on it if an assertion fails early.
    const auto ensure_release = at_scope_end([&] { release(); });

    IsolateShell(shell, dir);
    SECTION("/bin/bash")
    {
        shell.SetShellPath("/bin/bash");
        shell.AddCustomShellArgument("bash");
        shell.AddCustomShellArgument("--norc");
    }
    SECTION("/bin/zsh")
    {
        shell.SetShellPath("/bin/zsh");
        shell.AddCustomShellArgument("zsh");
        shell.AddCustomShellArgument("-f");
    }

    shell.SetOnPwdPrompt([&](std::string_view, bool) { ++prompts; });
    shell.SetOnChildOutput([&](const std::span<const std::byte> _data) {
        bool should_wait = false;
        {
            const std::lock_guard lock{output_mutex};
            output.append(reinterpret_cast<const char *>(_data.data()), _data.size());
            if( !phase1_triggered && output.contains("NC_PHASE1_READY") ) {
                phase1_triggered = true;
                should_wait = true;
            }
        }
        if( should_wait ) {
            phase1_seen.set_value();
            release_future.wait_for(5s);
        }
    });
    shell.SetOnStateChange([&](TaskState _state) {
        if( _state == TaskState::Dead ) {
            const std::lock_guard lock{output_mutex};
            if( !death_recorded ) {
                output_at_death = output;
                death_recorded = true;
            }
        }
    });

    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(WaitFor([&] { return prompts == 1; }, 5s));

    const auto cmd =
        fmt::format("exec 3>'{}'; printf '1' >&3; printf '%s%s\\n' 'NC_PHASE1_' 'READY'; read -r nc_go < '{}'; "
                    "printf '%s%s\\n' 'NC_FINAL_' 'TAIL_MARKER'; exit\n",
                    done_fifo.native(),
                    sync_fifo.native());
    shell.WriteChildInput(cmd);

    REQUIRE(phase1_future.wait_for(5s) == std::future_status::ready);

    // Use select() rather than poll(): on macOS poll() does not reliably wake on FIFO writer EOF.
    const auto wait_readable = [](int _fd, std::chrono::milliseconds _timeout) {
        fd_set readfds;
        FD_ZERO(&readfds);
        FD_SET(_fd, &readfds);
        timeval tv{};
        tv.tv_sec = static_cast<time_t>(_timeout.count() / 1000);
        tv.tv_usec = static_cast<suseconds_t>((_timeout.count() % 1000) * 1000);
        return select(_fd + 1, &readfds, nullptr, nullptr, &tv) > 0;
    };

    char byte = 0;
    REQUIRE(wait_readable(done_fd, 5000ms));
    REQUIRE(read(done_fd, &byte, 1) == 1);
    REQUIRE(byte == '1');

    constexpr std::string_view go = "go\n";
    REQUIRE(write(sync_fd, go.data(), go.size()) == static_cast<ssize_t>(go.size()));

    const auto eof_deadline = nc::base::machtime() + 5s;
    bool saw_eof = false;
    while( nc::base::machtime() < eof_deadline ) {
        if( !wait_readable(done_fd, 100ms) )
            continue;
        std::array<char, 64> buf{};
        const ssize_t rc = read(done_fd, buf.data(), buf.size());
        if( rc == 0 ) {
            saw_eof = true;
            break;
        }
        if( rc < 0 && errno != EAGAIN && errno != EINTR )
            break;
    }
    REQUIRE(saw_eof);

    release();

    REQUIRE(WaitFor(
        [&] {
            const std::lock_guard lock{output_mutex};
            return death_recorded;
        },
        5s));

    std::string final_output;
    {
        const std::lock_guard lock{output_mutex};
        final_output = output_at_death;
    }
    REQUIRE(final_output.contains("NC_FINAL_TAIL_MARKER"));

    shell.SetOnChildOutput({});
    shell.SetOnStateChange({});
    shell.SetOnPwdPrompt({});
}

TEST_CASE(PREFIX "SetOnStateChange callback is invoked unlocked and ChDir waits for target cwd before Shell state")
{
    const TempTestDir dir;
    const auto sub = std::filesystem::canonical(dir.directory) / "sub";
    std::filesystem::create_directory(sub);

    ShellTask shell;
    IsolateShell(shell, dir);
    shell.SetShellPath("/bin/bash");
    shell.AddCustomShellArgument("bash");
    shell.AddCustomShellArgument("--norc");

    std::atomic_bool chdir_started{false};
    std::atomic_bool saw_shell_after_chdir{false};
    std::atomic_bool saw_target_cwd_on_shell_state{false};
    std::atomic_bool saw_inactive_reentrant_ok{false};
    shell.SetOnStateChange([&](TaskState _state) {
        // Re-entering lock-acquiring ShellTask methods from on_state_changed must never deadlock.
        const std::string cwd = shell.CWD();
        [[maybe_unused]] const bool idle = shell.IsAtIdlePrompt();
        if( _state == TaskState::Shell && chdir_started.load(std::memory_order_acquire) ) {
            saw_target_cwd_on_shell_state.store(shell.IsCurrentWD(sub.native()) && !cwd.empty(),
                                                std::memory_order_release);
            saw_shell_after_chdir.store(true, std::memory_order_release);
        }
        if( _state == TaskState::Inactive ) {
            shell.ResizeWindow(100, 30);
            saw_inactive_reentrant_ok.store(true, std::memory_order_release);
        }
    });

    REQUIRE(shell.Launch(dir.directory));
    REQUIRE(WaitIdlePromptToSettle(shell));

    chdir_started.store(true, std::memory_order_release);
    REQUIRE(shell.ChDir(sub));
    REQUIRE(WaitFor([&] { return saw_shell_after_chdir.load(std::memory_order_acquire); }, 5s));
    CHECK(saw_target_cwd_on_shell_state.load(std::memory_order_acquire));

    shell.Terminate();
    CHECK(saw_inactive_reentrant_ok.load(std::memory_order_acquire));
}

TEST_CASE(PREFIX "SetOnStateChange serializes ordered notifications and Launch returns false on sync Terminate")
{
    const TempTestDir dir;

    SECTION("Synchronous Terminate inside on_state_changed(Shell) delivers Shell then Inactive and fails Launch")
    {
        std::mutex observed_mutex;
        std::vector<TaskState> observed;
        std::atomic_int active_callbacks{0};
        std::atomic_bool overlap_detected{false};

        ShellTask shell;
        IsolateShell(shell, dir);
        shell.SetShellPath("/bin/bash");
        shell.AddCustomShellArgument("bash");
        shell.AddCustomShellArgument("--norc");

        shell.SetOnStateChange([&](TaskState _state) {
            if( active_callbacks.fetch_add(1, std::memory_order_acq_rel) != 0 )
                overlap_detected.store(true, std::memory_order_release);
            const auto leave_cb = at_scope_end([&] { active_callbacks.fetch_sub(1, std::memory_order_acq_rel); });

            {
                const std::lock_guard lock{observed_mutex};
                observed.push_back(_state);
            }
            if( _state == TaskState::Shell )
                shell.Terminate();
        });

        CHECK_FALSE(shell.Launch(dir.directory));
        CHECK_FALSE(overlap_detected.load(std::memory_order_acquire));
        CHECK(shell.State() == TaskState::Inactive);
        const std::lock_guard lock{observed_mutex};
        CHECK(observed == std::vector<TaskState>{TaskState::Shell, TaskState::Inactive});
    }

    SECTION("Rapid commands deliver state transitions in strict order without concurrent callback execution")
    {
        std::mutex observed_mutex;
        std::condition_variable observed_cv;
        std::vector<TaskState> observed;
        size_t prompts_seen = 0;
        std::atomic_int active_callbacks{0};
        std::atomic_bool overlap_detected{false};

        ShellTask shell;
        IsolateShell(shell, dir);
        shell.SetShellPath("/bin/bash");
        shell.AddCustomShellArgument("bash");
        shell.AddCustomShellArgument("--norc");

        shell.SetOnPwdPrompt([&](std::string_view, bool) {
            {
                const std::lock_guard lock{observed_mutex};
                ++prompts_seen;
            }
            observed_cv.notify_all();
        });
        shell.SetOnStateChange([&](TaskState _state) {
            if( active_callbacks.fetch_add(1, std::memory_order_acq_rel) != 0 )
                overlap_detected.store(true, std::memory_order_release);
            const auto leave_cb = at_scope_end([&] { active_callbacks.fetch_sub(1, std::memory_order_acq_rel); });

            // Yield while delivering busy transitions to widen the window where io_queue finishes the command.
            if( _state == TaskState::ProgramInternal || _state == TaskState::ProgramExternal )
                std::this_thread::yield();

            {
                const std::lock_guard lock{observed_mutex};
                observed.push_back(_state);
            }
            observed_cv.notify_all();
        });

        REQUIRE(shell.Launch(dir.directory));
        REQUIRE(WaitIdlePromptToSettle(shell));

        constexpr size_t iterations = 20;
        std::vector<TaskState> expected;
        expected.reserve(1 + (iterations * 2) + 1);
        expected.push_back(TaskState::Shell);

        for( size_t i = 0; i < iterations; ++i ) {
            const bool use_external = (i % 2) == 1;
            const size_t target_count = expected.size() + 2;
            size_t target_prompts = 0;
            {
                const std::lock_guard lock{observed_mutex};
                target_prompts = prompts_seen + 1;
            }
            if( use_external ) {
                expected.push_back(TaskState::ProgramExternal);
                expected.push_back(TaskState::Shell);
                REQUIRE(shell.WriteCommandAtIdlePrompt(":\n") == ShellTask::CommandResult::Sent);
            }
            else {
                expected.push_back(TaskState::ProgramInternal);
                expected.push_back(TaskState::Shell);
                shell.WriteChildInput(":\r");
            }
            std::unique_lock lock{observed_mutex};
            REQUIRE(observed_cv.wait_for(
                lock, 5s, [&] { return observed.size() >= target_count && prompts_seen >= target_prompts; }));
        }

        shell.Terminate();
        expected.push_back(TaskState::Inactive);
        {
            std::unique_lock lock{observed_mutex};
            REQUIRE(observed_cv.wait_for(lock, 5s, [&] { return observed.size() >= expected.size(); }));
            CHECK(observed == expected);
        }
        CHECK_FALSE(overlap_detected.load(std::memory_order_acquire));
    }
}
