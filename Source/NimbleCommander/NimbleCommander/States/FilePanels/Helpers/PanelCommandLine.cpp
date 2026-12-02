// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "PanelCommandLine.h"
#include <Utility/PathManip.h>
#include <algorithm>

namespace nc::panel::cmdline {

static bool IsBlank(char _c) noexcept
{
    return _c == ' ' || _c == '\t';
}

static std::string_view Trim(std::string_view _s) noexcept
{
    while( !_s.empty() && IsBlank(_s.front()) )
        _s.remove_prefix(1);
    while( !_s.empty() && IsBlank(_s.back()) )
        _s.remove_suffix(1);
    return _s;
}

static std::string_view WithoutTrailingSlashes(std::string_view _s) noexcept
{
    while( _s.size() > 1 && _s.back() == '/' )
        _s.remove_suffix(1);
    return _s;
}

ParsedLine Parse(std::string_view _line)
{
    const std::string_view line = Trim(_line);
    if( line.empty() )
        return {};

    if( line.front() == '!' )
        return {.kind = ParsedLine::Kind::Run, .argument = std::string(Trim(line.substr(1)))};

    if( line == "cd" )
        return {.kind = ParsedLine::Kind::Navigate, .argument = "~"};

    if( line == "cd.." )
        return {.kind = ParsedLine::Kind::Navigate, .argument = ".."};

    if( line.size() > 2 && line.starts_with("cd") && IsBlank(line[2]) ) {
        const std::string_view path = Trim(line.substr(2));
        return {.kind = ParsedLine::Kind::Navigate, .argument = Unquote(path)};
    }

    return {.kind = ParsedLine::Kind::Navigate, .argument = Unquote(line)};
}

std::string Unquote(std::string_view _path)
{
    if( _path.size() >= 2 && (_path.front() == '\'' || _path.front() == '"') && _path.back() == _path.front() )
        return std::string(_path.substr(1, _path.size() - 2));

    std::string result;
    result.reserve(_path.size());
    for( size_t i = 0; i < _path.size(); ++i ) {
        if( _path[i] == '\\' && i + 1 < _path.size() && _path[i + 1] == ' ' )
            continue; // "\ " -> " "
        result += _path[i];
    }
    return result;
}

bool IsHomeRelative(std::string_view _path) noexcept
{
    return _path == "~" || _path.starts_with("~/");
}

std::string Resolve(std::string_view _path, std::string_view _base, std::string_view _home)
{
    if( _path.empty() )
        return {};

    std::string path(_path);
    if( path.front() == '~' && !IsHomeRelative(path) )
        path.insert(0, "./"); // "~name" is an item in the base folder, not another user's home folder

    const std::string expanded = utility::PathManip::Expand(path, _home, _base).native();
    return std::string(WithoutTrailingSlashes(expanded));
}

// Decodes the UTF-8 sequence at _text[_pos], strictly: no overlong forms, no surrogates, nothing above U+10FFFF.
// Advances _pos past it. Returns nothing if the sequence is not valid.
static std::optional<char32_t> DecodeUTF8(std::string_view _text, std::size_t &_pos) noexcept
{
    const auto byte = [&](std::size_t _i) { return static_cast<unsigned char>(_text[_i]); };
    const unsigned char b0 = byte(_pos);
    if( b0 < 0x80 ) {
        ++_pos;
        return b0;
    }
    std::size_t length = 0;
    char32_t cp = 0;
    unsigned char min1 = 0x80; // the allowed range of the second byte, which rules out overlong forms and surrogates
    unsigned char max1 = 0xBF;
    if( b0 >= 0xC2 && b0 <= 0xDF ) {
        length = 2;
        cp = b0 & 0x1F;
    }
    else if( b0 >= 0xE0 && b0 <= 0xEF ) {
        length = 3;
        cp = b0 & 0x0F;
        if( b0 == 0xE0 )
            min1 = 0xA0;
        if( b0 == 0xED )
            max1 = 0x9F;
    }
    else if( b0 >= 0xF0 && b0 <= 0xF4 ) {
        length = 4;
        cp = b0 & 0x07;
        if( b0 == 0xF0 )
            min1 = 0x90;
        if( b0 == 0xF4 )
            max1 = 0x8F;
    }
    else {
        return std::nullopt;
    }
    if( _pos + length > _text.size() )
        return std::nullopt;
    for( std::size_t i = 1; i < length; ++i ) {
        const unsigned char b = byte(_pos + i);
        const unsigned char lo = i == 1 ? min1 : 0x80;
        const unsigned char hi = i == 1 ? max1 : 0xBF;
        if( b < lo || b > hi )
            return std::nullopt;
        cp = (cp << 6) | (b & 0x3F);
    }
    _pos += length;
    return cp;
}

static bool IsUnsafeCodePoint(char32_t _cp) noexcept
{
    return _cp < 0x20 ||                   // C0 controls, including tab, line feed and carriage return
           _cp == 0x7F ||                  // DEL
           (_cp >= 0x80 && _cp <= 0x9F) || // C1 controls, including NEL (U+0085)
           _cp == 0x2028 ||                // line separator
           _cp == 0x2029;                  // paragraph separator
}

bool IsSafeText(std::string_view _text) noexcept
{
    std::size_t pos = 0;
    while( pos < _text.size() ) {
        const std::optional<char32_t> cp = DecodeUTF8(_text, pos);
        if( !cp || IsUnsafeCodePoint(*cp) )
            return false;
    }
    return true;
}

std::string QuoteForShell(std::string_view _text)
{
    std::string result;
    result.reserve(_text.size() + 2);
    result += '\'';
    for( const char c : _text ) {
        if( c == '\'' )
            result += "'\\''";
        else if( c == '!' )
            result += "'\\!'";
        else
            result += c;
    }
    result += '\'';
    return result;
}

std::optional<RunResult> CheckCommand(std::string_view _command, std::string_view _folder) noexcept
{
    if( Trim(_command).empty() )
        return RunResult::EmptyCommand;
    if( _command.size() > MaxCommandLength )
        return RunResult::CommandTooLong;
    if( !IsSafeText(_command) )
        return RunResult::UnsafeCommand;
    if( !IsSafeText(_folder) )
        return RunResult::UnsafeFolder;
    return std::nullopt;
}

std::expected<std::string, RunResult>
ComposeShellInput(std::string_view _command, std::string_view _folder, bool _shell_in_folder, ShellKind _shell)
{
    if( const std::optional<RunResult> refusal = CheckCommand(_command, _folder) )
        return std::unexpected(*refusal);
    if( _shell != ShellKind::Bash && _shell != ShellKind::ZSH && _shell != ShellKind::TCSH )
        return std::unexpected(RunResult::UnsupportedShell);

    std::string input;
    if( !_folder.empty() && !_shell_in_folder ) {
        if( _shell == ShellKind::TCSH )
            return std::unexpected(RunResult::TcshInOtherFolder);
        // "\builtin" is not an alias (it is quoted) and runs the shell's own cd and eval, not functions of the user.
        // "\cd" and "\eval" are quoted as well: zsh expands global aliases ("alias -g") anywhere in a line.
        input += "\\builtin \\cd -- ";
        input += QuoteForShell(WithoutTrailingSlashes(_folder));
        input += " && \\builtin \\eval -- ";
        input += QuoteForShell(_command);
    }
    else {
        input += _command;
    }
    input += '\n';

    if( input.size() > MaxShellInputLength )
        return std::unexpected(RunResult::InputTooLong);
    return input;
}

std::string PromptPath(std::string_view _folder, std::string_view _home)
{
    const std::string_view folder = WithoutTrailingSlashes(_folder);
    const std::string_view home = WithoutTrailingSlashes(_home);
    if( home.size() > 1 && folder.starts_with(home) && (folder.size() == home.size() || folder[home.size()] == '/') ) {
        std::string result = "~";
        result += folder.substr(home.size());
        return result;
    }
    return std::string(folder);
}

History::History(std::size_t _capacity) : m_Capacity(std::max<std::size_t>(_capacity, 1))
{
}

bool History::ShouldRemember(std::string_view _line) noexcept
{
    return !_line.empty() && !IsBlank(_line.front()) && _line.size() <= MaxEntryLength && !Trim(_line).empty();
}

void History::Add(std::string_view _line)
{
    if( !ShouldRemember(_line) )
        return;
    std::erase(m_Entries, _line);
    m_Entries.emplace_back(_line);
    ApplyCapacity();
}

void History::Assign(const std::vector<std::string> &_entries)
{
    m_Entries.clear();
    for( const auto &entry : _entries )
        if( ShouldRemember(entry) ) {
            std::erase(m_Entries, entry);
            m_Entries.emplace_back(entry);
        }
    ApplyCapacity();
}

const std::vector<std::string> &History::Entries() const noexcept
{
    return m_Entries;
}

void History::ApplyCapacity()
{
    if( m_Entries.size() > m_Capacity )
        m_Entries.erase(m_Entries.begin(),
                        m_Entries.begin() + static_cast<std::ptrdiff_t>(m_Entries.size() - m_Capacity));
}

std::optional<std::string> HistoryCursor::Previous(const History &_history, std::string_view _current)
{
    const auto &entries = _history.Entries();
    if( !m_Position ) {
        if( entries.empty() )
            return std::nullopt;
        m_Draft = _current;
        m_Position = entries.size();
    }
    const std::size_t position = std::min(*m_Position, entries.size());
    if( position == 0 )
        return std::nullopt;
    m_Position = position - 1;
    return entries[*m_Position];
}

std::optional<std::string> HistoryCursor::Next(const History &_history)
{
    if( !m_Position )
        return std::nullopt;
    const auto &entries = _history.Entries();
    const std::size_t position = *m_Position + 1;
    if( position >= entries.size() ) {
        std::string draft = std::move(m_Draft);
        Reset();
        return draft;
    }
    m_Position = position;
    return entries[position];
}

void HistoryCursor::Reset() noexcept
{
    m_Position.reset();
    m_Draft.clear();
}

bool HistoryCursor::IsNavigating() const noexcept
{
    return m_Position.has_value();
}

void TypedAtPrompt::Launched() noexcept
{
    const auto lock = std::lock_guard{m_InputLock};
    m_Typed = false;
    m_AwaitingFirstPrompt = true;
    m_InputMayBeQueued = false;
    m_SubmittedLine = false;
}

void TypedAtPrompt::Typed(std::string_view _bytes, bool _shell_state, bool _idle_prompt) noexcept
{
    if( _bytes.empty() )
        return;
    const auto lock = std::lock_guard{m_InputLock};
    if( _bytes == "\x03" && _shell_state ) {
        // Ctrl+C at the prompt discards the line. Before the first prompt it may only interrupt the shell's startup.
        if( m_AwaitingFirstPrompt )
            return;
        // A Ctrl+C taken by something a key binding started (e.g. fzf) leaves the line as it was.
        m_Typed = !_idle_prompt;
        m_InputMayBeQueued = !_idle_prompt;
        m_SubmittedLine = false;
        return;
    }
    // A paste with more bytes after the first line could still be queued after that line's prompt.
    if( !_shell_state || _bytes.substr(0, _bytes.size() - 1).find_first_of("\r\n") != std::string_view::npos )
        m_InputMayBeQueued = true;
    m_SubmittedLine = _shell_state && (_bytes.back() == '\r' || _bytes.back() == '\n');
    m_Typed = true;
}

void TypedAtPrompt::Prompt() noexcept
{
    const auto lock = std::lock_guard{m_InputLock};
    // A prompt can arrive just after the user starts typing for it. It only clears a submitted line.
    if( !m_AwaitingFirstPrompt && m_SubmittedLine )
        m_Typed = false;
    m_AwaitingFirstPrompt = false;
    m_SubmittedLine = false;
}

void TypedAtPrompt::WriteFailed() noexcept
{
    const auto lock = std::lock_guard{m_InputLock};
    m_Typed = true;
    m_SubmittedLine = false;
}

bool TypedAtPrompt::Any() const noexcept
{
    const auto lock = std::lock_guard{m_InputLock};
    return m_Typed || m_InputMayBeQueued;
}

} // namespace nc::panel::cmdline
