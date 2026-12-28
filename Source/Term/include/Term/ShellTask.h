// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "Task.h"
#include <filesystem>
#include <functional>
#include <string>
#include <thread>

// RTFM: https://hyperpolyglot.org/unix-shells

namespace nc::term {

class ShellTask : public Task
{
public:
    enum class TaskState : uint8_t {

        // initial state - shell is not initialized and is not running
        Inactive = 0,

        // shell is running normally
        Shell = 1,

        // a child program is running under shell, executed from it's command
        // line
        ProgramInternal = 2,

        // a child program is running under shell, executed from NC's UI.
        // shell gets this state right before the actual execution, i.e. there's
        // a bit of delay the child process is spawned.
        ProgramExternal = 3,

        // shell died
        Dead = 4
    };

    enum class ShellType : int8_t {
        Unknown = -1,
        Bash = 0,
        ZSH = 1,
        TCSH = 2
    };

    using OnStateChange = std::function<void(TaskState _new_state)>;
    using OnPwdPrompt = std::function<void(std::string_view _cwd, bool _changed)>;
    using OnChildOutput = std::function<void(std::span<const std::byte> _data)>;

    ShellTask();
    ShellTask(const ShellTask &) = delete;
    ~ShellTask();

    ShellTask &operator=(const ShellTask &) = delete;

    // _callback will be called with any output from the child shell process, unless the output is suppressed.
    void SetOnChildOutput(OnChildOutput _callback);

    // _callback can be called from a background thread
    void SetOnPwdPrompt(OnPwdPrompt _callback);

    /**
     * Set a callback to be notified each time the shell state changes.
     * _callback can be called from a background thread.
     */
    void SetOnStateChange(OnStateChange _callback);

    /**
     * Sets the desired custom shell path.
     * If none was specified - default login shell will be used.
     * Should be called before Launch().
     */
    void SetShellPath(const std::filesystem::path &_shell_path);
    static std::filesystem::path DefaultShellPath();

    /**
     * Adds an argument to be passed to the shell upon startup.
     * This will OVERRIDE the default ones that ShellTask automatically feeds
     * the shell with.
     */
    void AddCustomShellArgument(std::string_view argument);

    /**
     * Sets a value to be fed into the spawned shell task ***upon startup***.
     */
    void SetEnvVar(std::string_view _var, std::string_view _value);

    // Launches current shell at _work_dir
    bool Launch(const std::filesystem::path &_work_dir);

    void Terminate();

    /**
     * Asks shell to change current working directory.
     * TaskState should be Shell, otherwise will do nothing.
     * Does sync I/O on access checking, thus may cause blocking.
     * Returns true if the chdir command was accepted and written/queued to the shell.
     * Thread-safe.
     */
    bool ChDir(const std::filesystem::path &_new_cwd);

    /**
     * executes a binary file in a directory using ./filename.
     * _at can be NULL. if it is the same as CWD - then ignored.
     * _parameters can be NULL. if they are not NULL - this string should be
     * escaped in advance - this function doesn't convert is anyhow.
     */
    void Execute(const char *_short_fn, const char *_at, const char *_parameters);

    // Executes a binary at its full path.
    // Arguments are separated by space and are always shell-escaped.
    // If _at is non-empty and differs from the current working directory, changes directory first.
    void ExecuteWithFullPath(const std::filesystem::path &_binary_path,
                             std::span<const std::string> _arguments,
                             const std::filesystem::path &_at = {});

    /**
     * Can be used in any TermShellTask state.
     * If shell is alive - will send actual resize signal, otherwise will only
     * set internal width and height.
     */
    void ResizeWindow(int _sx, int _sy);

    /**
     * Feeds child process with arbitrary input data.
     * Task state should not be Inactive or Dead.
     * Thread-safe.
     */
    void WriteChildInput(std::string_view _data);

    enum class CommandResult : unsigned char {
        // The whole line was written; the state is ProgramExternal until the next prompt.
        Sent,
        // The shell is not idle at its prompt (see IsAtIdlePrompt()), or another thread is writing to the terminal.
        Busy,
        // The line couldn't be written completely; the part that was written may wait at the prompt.
        Failed
    };

    /**
     * Writes a command line, which must end with a newline, if the shell is idle at its prompt. Checking and writing
     * are one step: nothing can change in between. The state is set to ProgramExternal before writing, so that a
     * prompt of a fast command can't arrive before it; the state-change callback is called afterwards, once the lock
     * is released. The write never blocks: if the line can't be written completely, the state is set back to Shell,
     * unless a part that ends a line (newline, carriage return, Ctrl+C) was written, which the shell carries out.
     * It doesn't know about text the user has typed: that is up to the caller.
     * Thread-safe.
     */
    CommandResult WriteCommandAtIdlePrompt(std::string_view _line);

    /**
     * Returns the current shell task state.
     * Thread-safe.
     */
    [[nodiscard]] TaskState State() const;

    /**
     * Current working directory. With trailing slash, in form: /Users/migun/.
     * Return string by value to minimize potential chance to get race
     * condition. Thread-safe.
     */
    [[nodiscard]] std::string CWD() const;

    /**
     * True if _what names the shell's current working directory. Compares the folders, not only the paths: a shell
     * started in /tmp reports /private/tmp, and both are the same folder here. May do file I/O, without holding a lock.
     * Thread-safe.
     */
    [[nodiscard]] bool IsCurrentWD(std::string_view _what) const;

    /**
     * returns a list of children excluding topmost shell (ie bash).
     * Thread-safe.
     */
    [[nodiscard]] std::vector<std::string> ChildrenList() const;

    /**
     * Returns  a PID of a shell if any, -1 otherwise.
     * Thread-safe.
     */
    [[nodiscard]] int ShellPID() const;

    /**
     * Returns  a PID of a process currently executed by a shell.
     * Will return -1 if there's no children on shell or on any errors.
     * Based on same mech as ChildrenList() so may be time-costly.
     * Thread-safe.
     */
    [[nodiscard]] int ShellChildPID() const;

    /**
     * True if the shell is waiting at its prompt, so that input typed now becomes its next command line:
     * - the state is Shell and the shell has shown at least one prompt since it was launched,
     * - no ChDir() is in progress,
     * - the shell's process group owns the terminal (tcgetpgrp), i.e. no job runs in the foreground,
     * - no other live process is in the shell's process group, e.g. a program started by a key binding of the line
     *   editor. Zombies don't count; jobs in the background have process groups of their own.
     * When in doubt it returns false. Asks the system about the shell's process group only, which is cheap.
     * Thread-safe.
     */
    [[nodiscard]] bool IsAtIdlePrompt() const;

    /**
     * Returns a shell type, depending on a startup path, regardless of an actual state
     */
    [[nodiscard]] ShellType GetShellType() const;

private:
    [[nodiscard]] std::string ComposePromptCommand() const;
    struct Impl;
    std::unique_ptr<Impl> I;
};

} // namespace nc::term
