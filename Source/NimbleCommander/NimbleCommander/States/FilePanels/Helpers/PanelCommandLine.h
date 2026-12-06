// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once

#include <cstddef>
#include <expected>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

// The logic behind the command line below the panels, kept free of AppKit so that it can be unit-tested.
namespace nc::panel::cmdline {

// What a line typed into the command line asks for.
struct ParsedLine {
    enum class Kind : unsigned char {
        // Nothing but whitespace.
        Empty,
        // A path, or "cd <path>": the active panel should go there.
        Navigate,
        // "!command": the command should run in a terminal.
        Run
    };

    Kind kind = Kind::Empty;

    // Navigate: the path as typed, with surrounding quotes and escaped spaces removed.
    // Run: the command after "!", without the leading and trailing whitespace. May be empty for a lone "!".
    std::string argument;
};

// Splits a line into one of the kinds above. "cd" alone means the home folder ("~"), "cd.." means "..".
ParsedLine Parse(std::string_view _line);

// Removes quotes around a whole path ('a b' or "a b") or, if it isn't quoted, shell escapes of spaces ("a\ b").
std::string Unquote(std::string_view _path);

// True if the path is relative to the home folder ("~" or "~/...").
bool IsHomeRelative(std::string_view _path) noexcept;

// Resolves a path against a base folder: absolute paths stay as they are, "~" means _home, anything else is
// relative to _base. "." and ".." are resolved lexically. The result is absolute and has no trailing slash,
// except for the root "/". Returns an empty string for an empty path.
std::string Resolve(std::string_view _path, std::string_view _base, std::string_view _home);

// True if the text is valid UTF-8 without characters that could make a shell or a terminal do something else than
// what is shown: C0 controls including tab and line breaks, DEL, C1 controls (U+0080-U+009F) and the Unicode line and
// paragraph separators (U+2028, U+2029). A pasted multi-line text would otherwise run several commands at once.
bool IsSafeText(std::string_view _text) noexcept;

// Quotes a string for a POSIX shell, zsh and tcsh alike: single quotes, with ' and ! (history expansion in
// tcsh) escaped outside of them.
std::string QuoteForShell(std::string_view _text);

// The shells a terminal can run, see nc::term::ShellTask::ShellType.
enum class ShellKind : unsigned char {
    Unknown,
    Bash,
    ZSH,
    TCSH
};

// The outcome of an attempt to run "!command" in a terminal.
enum class RunResult : unsigned char {
    // The command was typed into the shell.
    Sent,
    // A program is running in the terminal, it is changing its folder, or its shell hasn't shown a prompt yet.
    Busy,
    // Something has been typed into the terminal since its prompt (or before its first prompt), see TypedAtPrompt.
    TextAtPrompt,
    // The terminal didn't get ready in time, was hidden, its shell couldn't be started, or the command couldn't be
    // written to it.
    NotReady,
    // The window was closed while its terminal was starting; there is nobody to tell.
    WindowClosed,
    // Nothing to run.
    EmptyCommand,
    // The command isn't valid UTF-8 or contains control characters, see IsSafeText().
    UnsafeCommand,
    // The same for the folder the command should run in.
    UnsafeFolder,
    // The command is longer than MaxCommandLength.
    CommandTooLong,
    // The command together with changing the folder is longer than MaxShellInputLength.
    InputTooLong,
    // The shell is not one of the supported ones.
    UnsupportedShell,
    // tcsh is in another folder; it can't change the folder first safely, see ComposeShellInput().
    TcshInOtherFolder
};

// The longest command that can be run, in bytes.
inline constexpr std::size_t MaxCommandLength = 1000;

// The most that is typed into a shell at once, in bytes, including the newline: below the terminal's input line limit
// (MAX_CANON is 1024 on macOS), so that a line is never cut off.
inline constexpr std::size_t MaxShellInputLength = 1020;

// Checks what doesn't depend on the shell: the command isn't empty, not longer than MaxCommandLength, and both the
// command and the folder are safe text. Returns the reason for refusing, or nothing if the command may run.
std::optional<RunResult> CheckCommand(std::string_view _command, std::string_view _folder) noexcept;

// The text to type into a shell to run _command in _folder, including the trailing newline. This is the only place
// that decides what is sent: it checks the command and the folder with CheckCommand() and refuses anything that is not
// safe to type.
// _shell_in_folder tells whether the shell's current folder is _folder. The caller decides it by comparing the folders
// themselves (e.g. nc::term::ShellTask::IsCurrentWD()), not their paths: a shell started in /tmp reports
// /private/tmp.
// If the shell is already in _folder (or _folder is empty), the command is typed as it is. Otherwise the shell first
// changes to _folder and runs the command only if that worked:
// "\builtin \cd -- '<folder>' && \builtin \eval -- '<command>'". The command is quoted as a whole, so that nothing
// in it (";", "||", "}", "#") can run when "cd" fails; "--" makes a command starting with "-" a command, not an option
// of eval; "\builtin" skips aliases and functions named cd or eval, and quoting "\cd" and "\eval" also zsh's global
// aliases. tcsh repeats its history substitution ("!", "^") inside eval, so with tcsh the folder can't be changed this
// way and the command is refused.
std::expected<std::string, RunResult>
ComposeShellInput(std::string_view _command, std::string_view _folder, bool _shell_in_folder, ShellKind _shell);

// The folder shown in front of the command line: the home folder is abbreviated as "~", the trailing slash is
// dropped except for the root folder.
std::string PromptPath(std::string_view _folder, std::string_view _home);

// A list of entered lines, the newest last. One list is shared by all windows; each command line walks it with its own
// HistoryCursor.
class History
{
public:
    static constexpr std::size_t DefaultCapacity = 50;

    // Longer lines are not remembered.
    static constexpr std::size_t MaxEntryLength = MaxCommandLength;

    explicit History(std::size_t _capacity = DefaultCapacity);

    // True if the line is to be remembered: not blank, not longer than MaxEntryLength and, like with the shells'
    // HISTCONTROL=ignorespace / HIST_IGNORE_SPACE, not starting with a space or a tab. A leading space thus keeps a
    // command with a password or a token out of the history and out of the state file.
    static bool ShouldRemember(std::string_view _line) noexcept;

    // Adds a line as the newest one, if ShouldRemember() allows it. An older identical line is removed.
    void Add(std::string_view _line);

    // Replaces all entries, e.g. with the ones loaded from disk (oldest first). Lines that ShouldRemember() rejects
    // are dropped.
    void Assign(const std::vector<std::string> &_entries);

    [[nodiscard]] const std::vector<std::string> &Entries() const noexcept;

private:
    void ApplyCapacity();

    std::size_t m_Capacity;
    std::vector<std::string> m_Entries;
};

// Up/Down navigation through a History, like in a shell. Each command line has its own cursor, so that windows don't
// disturb each other. The history may change while navigating; the position is then kept within its bounds.
class HistoryCursor
{
public:
    // Moves one entry back in time. _current is the text in the field; it is kept when navigation starts so that
    // Next() can return to it. Returns nothing if there is no older entry.
    std::optional<std::string> Previous(const History &_history, std::string_view _current);

    // Moves one entry forward in time. After the newest entry it returns the text that was in the field before
    // navigation started and ends the navigation. Returns nothing if no navigation is going on.
    std::optional<std::string> Next(const History &_history);

    // Forgets the position and the kept text, e.g. when the text is edited or the field loses the focus.
    void Reset() noexcept;

    [[nodiscard]] bool IsNavigating() const noexcept;

private:
    // Index of the shown entry while navigating.
    std::optional<std::size_t> m_Position;
    std::string m_Draft;
};

// What a terminal view knows about text typed into its shell: whether something may have been typed since the shell's
// last prompt, so that a command typed now would be appended to it or taken as keys of the line editor. Keys that
// leave the screen as it was count too, e.g. Escape switching a vi-mode editor to command mode, or a Ctrl+X prefix.
// Keys typed while a program runs and multi-line pastes can leave input at a later prompt. Only an interrupt
// at the idle prompt clears that uncertainty. This check is used by the command bar.
// Keys come on the main queue, prompts on a background queue: thread-safe.
class TypedAtPrompt
{
public:
    // A new shell is being started; it hasn't shown its first prompt yet.
    void Launched() noexcept;

    // The user typed _bytes into the terminal (keys, pasted text, a file name put in). _shell_state: the shell task is
    // in its Shell state, so that a lone Ctrl+C discards the line at its prompt rather than going to a program.
    // _idle_prompt: for a lone Ctrl+C, whether nothing runs at the prompt either (see ShellTask::IsAtIdlePrompt()):
    // a Ctrl+C that cancels e.g. fzf started by a key binding leaves the typed line in place.
    void Typed(std::string_view _bytes, bool _shell_state, bool _idle_prompt = true) noexcept;

    // The shell has shown a prompt.
    void Prompt() noexcept;

    // A command line couldn't be written completely: a part of it may wait at the prompt.
    void WriteFailed() noexcept;

    [[nodiscard]] bool Any() const noexcept;

private:
    mutable std::mutex m_InputLock;
    bool m_Typed = false;
    bool m_AwaitingFirstPrompt = false;
    bool m_InputMayBeQueued = false;
    bool m_SubmittedLine = false;
};

} // namespace nc::panel::cmdline

#ifdef __OBJC__
#include <Foundation/Foundation.h>

namespace nc::panel::cmdline {

// The UTF-8 bytes of the whole string. Unlike -UTF8String, an embedded NUL character doesn't cut the text short, so
// that it can be detected and refused. Returns nothing if the string can't be converted, e.g. because of an unpaired
// surrogate.
inline std::optional<std::string> ToUTF8(NSString *_string)
{
    if( _string == nil || _string.length == 0 )
        return std::string{};
    NSData *const data = [_string dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:false];
    if( data == nil )
        return std::nullopt;
    return std::string(static_cast<const char *>(data.bytes), data.length);
}

} // namespace nc::panel::cmdline
#endif
