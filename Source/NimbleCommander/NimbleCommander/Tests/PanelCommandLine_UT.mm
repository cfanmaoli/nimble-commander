// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/States/FilePanels/Actions/ExecuteInTerminal.h>
#include <NimbleCommander/States/FilePanels/Helpers/PanelCommandLine.h>
#include <Term/Task.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <fstream>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#define PREFIX "nc::panel::cmdline "

using namespace nc::panel::cmdline;
using Kind = ParsedLine::Kind;

TEST_CASE(PREFIX "Parse recognises empty lines, paths, cd and commands")
{
    struct TC {
        std::string_view line;
        Kind kind;
        std::string_view argument;
    } const tcs[] = {
        {.line = "", .kind = Kind::Empty, .argument = ""},
        {.line = "   \t ", .kind = Kind::Empty, .argument = ""},
        {.line = "/Users/me", .kind = Kind::Navigate, .argument = "/Users/me"},
        {.line = "  ../foo  ", .kind = Kind::Navigate, .argument = "../foo"},
        {.line = "~/Documents", .kind = Kind::Navigate, .argument = "~/Documents"},
        {.line = "cd", .kind = Kind::Navigate, .argument = "~"},
        {.line = "  cd  ", .kind = Kind::Navigate, .argument = "~"},
        {.line = "cd ..", .kind = Kind::Navigate, .argument = ".."},
        {.line = "cd..", .kind = Kind::Navigate, .argument = ".."},
        {.line = "cd\t/tmp", .kind = Kind::Navigate, .argument = "/tmp"},
        {.line = "cd   My Folder", .kind = Kind::Navigate, .argument = "My Folder"},
        {.line = "cd 'My Folder'", .kind = Kind::Navigate, .argument = "My Folder"},
        {.line = "cd My\\ Folder", .kind = Kind::Navigate, .argument = "My Folder"},
        {.line = "\"/Volumes/Data Disk\"", .kind = Kind::Navigate, .argument = "/Volumes/Data Disk"},
        {.line = "cdrom", .kind = Kind::Navigate, .argument = "cdrom"}, // a folder named "cdrom", not "cd rom"
        {.line = "cd.", .kind = Kind::Navigate, .argument = "cd."},
        {.line = "!ls -la", .kind = Kind::Run, .argument = "ls -la"},
        {.line = "  !  make test  ", .kind = Kind::Run, .argument = "make test"},
        {.line = "!", .kind = Kind::Run, .argument = ""},
        {.line = "!cd /tmp", .kind = Kind::Run, .argument = "cd /tmp"},
        {.line = "foo!", .kind = Kind::Navigate, .argument = "foo!"},
    };
    for( const auto &tc : tcs ) {
        INFO(tc.line);
        const ParsedLine parsed = Parse(tc.line);
        CHECK(parsed.kind == tc.kind);
        CHECK(parsed.argument == tc.argument);
    }
}

TEST_CASE(PREFIX "Unquote")
{
    CHECK(Unquote("'a b'") == "a b");
    CHECK(Unquote("\"a b\"") == "a b");
    CHECK(Unquote("'a b\"") == "'a b\"");
    CHECK(Unquote("a\\ b\\ c") == "a b c");
    CHECK(Unquote("a\\b") == "a\\b");
    CHECK(Unquote("'") == "'");
    CHECK(Unquote("") == "");
}

TEST_CASE(PREFIX "IsHomeRelative")
{
    CHECK(IsHomeRelative("~"));
    CHECK(IsHomeRelative("~/"));
    CHECK(IsHomeRelative("~/Documents"));
    CHECK(!IsHomeRelative("~user"));
    CHECK(!IsHomeRelative("/~"));
    CHECK(!IsHomeRelative("Documents"));
}

TEST_CASE(PREFIX "Resolve paths against a base folder")
{
    const std::string_view base = "/Users/me/Projects/";
    const std::string_view home = "/Users/me/";
    struct TC {
        std::string_view path;
        std::string_view expected;
    } const tcs[] = {
        {.path = "", .expected = ""},
        {.path = "/", .expected = "/"},
        {.path = "/tmp", .expected = "/tmp"},
        {.path = "/tmp/", .expected = "/tmp"},
        {.path = "/tmp/../var/./log", .expected = "/var/log"},
        {.path = "/..", .expected = "/"},
        {.path = "~", .expected = "/Users/me"},
        {.path = "~/", .expected = "/Users/me"},
        {.path = "~/Documents/", .expected = "/Users/me/Documents"},
        {.path = "~/..", .expected = "/Users"},
        {.path = "~user", .expected = "/Users/me/Projects/~user"},
        {.path = ".", .expected = "/Users/me/Projects"},
        {.path = "..", .expected = "/Users/me"},
        {.path = "../..", .expected = "/Users"},
        {.path = "../../../../..", .expected = "/"},
        {.path = "src", .expected = "/Users/me/Projects/src"},
        {.path = "src/main.cpp", .expected = "/Users/me/Projects/src/main.cpp"},
        {.path = "./src/../docs", .expected = "/Users/me/Projects/docs"},
        {.path = "My Folder", .expected = "/Users/me/Projects/My Folder"},
    };
    for( const auto &tc : tcs ) {
        INFO(tc.path);
        CHECK(Resolve(tc.path, base, home) == tc.expected);
    }

    // The base folder may come without a trailing slash, and the root is a valid base.
    CHECK(Resolve("..", "/Users/me/Projects", home) == "/Users/me");
    CHECK(Resolve("..", "/", home) == "/");
    CHECK(Resolve("etc", "/", home) == "/etc");
}

TEST_CASE(PREFIX "IsSafeText accepts ordinary text")
{
    CHECK(IsSafeText(""));
    CHECK(IsSafeText("ls -la | grep 'x' && echo \"$HOME\" # done"));
    CHECK(IsSafeText("Grüße/日本語/emoji 😀"));
    CHECK(IsSafeText("/Users/me/My Folder"));
    CHECK(IsSafeText("\u00A0\u00FF\u2027\u202A\U0010FFFF")); // the neighbours of the refused ranges
}

TEST_CASE(PREFIX "IsSafeText refuses control characters, separators and invalid UTF-8")
{
    const std::string_view unsafe[] = {
        "ls\nrm -rf x",              // line feed
        "ls\r",                      // carriage return
        "echo\ttab",                 // tab: completion in an interactive shell
        std::string_view("a\0b", 3), // NUL
        "x\x03touch /tmp/pwn",       // Ctrl+C
        "x\x15touch /tmp/pwn",       // Ctrl+U
        "a\x1b[31m",                 // escape sequence
        "a\x7f",                     // DEL
        "a\u0080b",                  // C1, first
        "a\u0085b",                  // NEL
        "a\u009Fb",                  // C1, last
        "echo ok\u2028; rm -rf ~",   // line separator
        "echo ok\u2029; rm -rf ~",   // paragraph separator
        "a\x80z",                    // a lone continuation byte
        // NOLINTNEXTLINE(bugprone-suspicious-missing-comma)
        "a\x9b"
        "31m",               // a raw C1 byte (CSI in 8-bit terminals)
        "a\xC0\x8A",         // overlong line feed
        "a\xE0\x80\x8A",     // overlong line feed, 3 bytes
        "a\xC2",             // truncated
        "a\xE2\x80",         // truncated
        "a\xED\xA0\x80",     // a surrogate
        "a\xF4\x90\x80\x80", // above U+10FFFF
        "a\xFF",             // never valid
    };
    for( const auto text : unsafe ) {
        INFO(text);
        CHECK(!IsSafeText(text));
    }
}

TEST_CASE(PREFIX "ToUTF8 keeps embedded NUL characters")
{
    const unichar chars[] = {'!', 'r', 'm', ' ', '~', '/', 0, 'x'};
    NSString *const with_nul = [NSString stringWithCharacters:chars length:std::size(chars)];
    const std::optional<std::string> utf8 = ToUTF8(with_nul);
    REQUIRE(utf8);
    CHECK(*utf8 == std::string_view("!rm ~/\0x", 8));
    CHECK(!IsSafeText(*utf8));
    CHECK(Parse(*utf8).argument.size() == 7);

    CHECK(ToUTF8(nil) == "");
    CHECK(ToUTF8(@"") == "");
    CHECK(ToUTF8(@"Grüße") == "Grüße");

    const unichar lone_surrogate[] = {'a', 0xD800, 'b'};
    CHECK(ToUTF8([NSString stringWithCharacters:lone_surrogate length:std::size(lone_surrogate)]) == std::nullopt);
}

TEST_CASE(PREFIX "QuoteForShell")
{
    CHECK(QuoteForShell("") == "''");
    CHECK(QuoteForShell("/Users/me/My Folder") == "'/Users/me/My Folder'");
    CHECK(QuoteForShell("it's") == "'it'\\''s'");
    CHECK(QuoteForShell("wow!") == "'wow'\\!''");
    CHECK(QuoteForShell("$HOME `x` *") == "'$HOME `x` *'");
}

TEST_CASE(PREFIX "ComposeShellInput")
{
    using enum ShellKind;
    constexpr bool InFolder = true;
    constexpr bool Elsewhere = false;
    SECTION("The shell is already in the folder: the command is typed as it is")
    {
        for( const ShellKind shell : {Bash, ZSH, TCSH} ) {
            CHECK(ComposeShellInput("ls -la", "/Users/me/", InFolder, shell) == "ls -la\n");
            CHECK(ComposeShellInput("echo hi!", "/Users/me", InFolder, shell) == "echo hi!\n");
            CHECK(ComposeShellInput("-n", "/Users/me", InFolder, shell) == "-n\n");
        }
        // The caller compares the folders, not their paths: a tcsh started in /tmp reports /private/tmp and still
        // gets the command.
        CHECK(ComposeShellInput("ls", "/tmp", InFolder, TCSH) == "ls\n");
    }
    SECTION("No folder means the shell's current one")
    {
        CHECK(ComposeShellInput("ls", "", Elsewhere, Bash) == "ls\n");
        CHECK(ComposeShellInput("ls", "", Elsewhere, TCSH) == "ls\n");
    }
    SECTION("The shell is elsewhere: a failed cd runs nothing of the command")
    {
        for( const ShellKind shell : {Bash, ZSH} ) {
            CHECK(ComposeShellInput("ls", "/Users/me/My Folder/", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/Users/me/My Folder' && \\builtin \\eval -- 'ls'\n");
            CHECK(ComposeShellInput("make", "/", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/' && \\builtin \\eval -- 'make'\n");
            // Everything after "&&" is a single quoted word: ";", "||", "}" and "#" can't escape it.
            CHECK(ComposeShellInput("make; rm -rf build", "/a", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/a' && \\builtin \\eval -- 'make; rm -rf build'\n");
            CHECK(ComposeShellInput("test -f ok || rm *", "/a", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/a' && \\builtin \\eval -- 'test -f ok || rm *'\n");
            CHECK(ComposeShellInput("true; }; touch x; {", "/a", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/a' && \\builtin \\eval -- 'true; }; touch x; {'\n");
            CHECK(ComposeShellInput("echo 'a!b' \"it's\" # c", "/a/it's!", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/a/it'\\''s'\\!'' && \\builtin \\eval -- 'echo '\\''a'\\!'b'\\'' \"it'\\''s\" # "
                  "c'\n");
            CHECK(ComposeShellInput("sleep 1 &", "/a", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/a' && \\builtin \\eval -- 'sleep 1 &'\n");
            // A command starting with "-" is a command for eval, not an option of it.
            CHECK(ComposeShellInput("-n", "/a", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/a' && \\builtin \\eval -- '-n'\n");
            CHECK(ComposeShellInput("-", "/a", Elsewhere, shell) ==
                  "\\builtin \\cd -- '/a' && \\builtin \\eval -- '-'\n");
        }
    }
    SECTION("tcsh repeats history substitution inside eval, so it isn't asked to change the folder")
    {
        CHECK(ComposeShellInput("ls", "/Users/me", Elsewhere, TCSH) == std::unexpected(RunResult::TcshInOtherFolder));
    }
    SECTION("Unknown shells are refused")
    {
        CHECK(ComposeShellInput("ls", "/tmp", InFolder, Unknown) == std::unexpected(RunResult::UnsupportedShell));
    }
    SECTION("Empty commands are refused")
    {
        CHECK(ComposeShellInput("", "/tmp", InFolder, Bash) == std::unexpected(RunResult::EmptyCommand));
        CHECK(ComposeShellInput("  ", "/tmp", InFolder, Bash) == std::unexpected(RunResult::EmptyCommand));
    }
    SECTION("Control characters in the command are refused")
    {
        for( const std::string_view command :
             {"ls\nrm -rf ~", "ls\trm", "x\x03rm", "x\x15rm", "ls\u2028rm", "ls\u0085rm", "ls\x80"} ) {
            INFO(command);
            CHECK(ComposeShellInput(command, "/tmp", InFolder, Bash) == std::unexpected(RunResult::UnsafeCommand));
            CHECK(ComposeShellInput(command, "/a", Elsewhere, ZSH) == std::unexpected(RunResult::UnsafeCommand));
        }
        CHECK(ComposeShellInput(std::string_view("rm ~/\0x", 7), "/tmp", InFolder, Bash) ==
              std::unexpected(RunResult::UnsafeCommand));
    }
    SECTION("Control characters in the folder are refused, also when no cd is needed")
    {
        for( const std::string_view folder : {"/tmp/x\x03touch pwn #",
                                              "/tmp/x\x15touch pwn #",
                                              "/tmp/x\ntouch pwn\n",
                                              "/tmp/x\ty",
                                              "/tmp/x\u2028y",
                                              "/tmp/x\u009By",
                                              "/tmp/x\x9By"} ) {
            INFO(folder);
            CHECK(ComposeShellInput("ls", folder, Elsewhere, Bash) == std::unexpected(RunResult::UnsafeFolder));
            CHECK(ComposeShellInput("ls", folder, InFolder, ZSH) == std::unexpected(RunResult::UnsafeFolder));
            CHECK(ComposeShellInput("ls", folder, InFolder, TCSH) == std::unexpected(RunResult::UnsafeFolder));
        }
        CHECK(ComposeShellInput("ls", std::string_view("/tmp/a\0b", 8), Elsewhere, Bash) ==
              std::unexpected(RunResult::UnsafeFolder));
    }
    SECTION("Long commands are refused")
    {
        const std::string longest(MaxCommandLength, 'x');
        CHECK(ComposeShellInput(longest, "/tmp", InFolder, Bash) == longest + "\n");
        CHECK(ComposeShellInput(longest + "x", "/tmp", InFolder, Bash) == std::unexpected(RunResult::CommandTooLong));
        // With changing the folder, the whole line must stay below the terminal's limit.
        CHECK(ComposeShellInput(longest, "/a", Elsewhere, Bash) == std::unexpected(RunResult::InputTooLong));
        const std::string many_quotes(300, '\'');
        CHECK(ComposeShellInput(many_quotes, "/a", Elsewhere, Bash) == std::unexpected(RunResult::InputTooLong));
        const std::string folder = "/" + std::string(99, 'f');
        const std::string fits(MaxShellInputLength - folder.size() -
                                   std::string_view("\\builtin \\cd -- '' && \\builtin \\eval -- ''\n").size(),
                               'x');
        CHECK(ComposeShellInput(fits, folder, Elsewhere, Bash)->size() == MaxShellInputLength);
        CHECK(ComposeShellInput(fits + "x", folder, Elsewhere, Bash) == std::unexpected(RunResult::InputTooLong));
    }
}

TEST_CASE(PREFIX "PromptPath")
{
    CHECK(PromptPath("/Users/me/", "/Users/me/") == "~");
    CHECK(PromptPath("/Users/me/Documents/", "/Users/me") == "~/Documents");
    CHECK(PromptPath("/Users/meandyou/", "/Users/me/") == "/Users/meandyou");
    CHECK(PromptPath("/", "/Users/me/") == "/");
    CHECK(PromptPath("/tmp/", "/") == "/tmp");
}

TEST_CASE(PREFIX "History keeps the newest entries without duplicates")
{
    History h(3);
    h.Add("a");
    h.Add("");
    h.Add("   ");
    h.Add("b");
    h.Add("a");
    CHECK(h.Entries() == std::vector<std::string>{"b", "a"});
    h.Add("c");
    h.Add("d");
    CHECK(h.Entries() == std::vector<std::string>{"a", "c", "d"});

    h.Assign({"x", "y", "x", "", "z", "w"});
    // A repeated line counts as the newer one, like with Add().
    CHECK(h.Entries() == std::vector<std::string>{"x", "z", "w"});
}

TEST_CASE(PREFIX "History doesn't remember lines starting with a space, or long ones")
{
    CHECK(History::ShouldRemember("!ls"));
    CHECK(History::ShouldRemember("~/Documents"));
    CHECK(!History::ShouldRemember(" !export TOKEN=secret"));
    CHECK(!History::ShouldRemember("\t!export TOKEN=secret"));
    CHECK(!History::ShouldRemember(""));
    CHECK(!History::ShouldRemember("  "));
    CHECK(History::ShouldRemember(std::string(History::MaxEntryLength, 'x')));
    CHECK(!History::ShouldRemember(std::string(History::MaxEntryLength + 1, 'x')));

    History h;
    h.Add("!ls");
    h.Add(" !export TOKEN=secret");
    h.Add(std::string(History::MaxEntryLength + 1, 'x'));
    CHECK(h.Entries() == std::vector<std::string>{"!ls"});

    // Also entries in an older state file are filtered.
    h.Assign({"!ls", " !secret", std::string(History::MaxEntryLength + 1, 'x'), "/tmp"});
    CHECK(h.Entries() == std::vector<std::string>{"!ls", "/tmp"});
}

TEST_CASE(PREFIX "HistoryCursor")
{
    History h;
    HistoryCursor c;
    SECTION("Empty history")
    {
        CHECK(c.Previous(h, "typed") == std::nullopt);
        CHECK(c.Next(h) == std::nullopt);
        CHECK(!c.IsNavigating());
    }
    SECTION("Up walks back, Down walks forward and returns to the typed text")
    {
        h.Add("one");
        h.Add("two");
        h.Add("three");
        CHECK(c.Next(h) == std::nullopt);
        CHECK(c.Previous(h, "draft") == "three");
        CHECK(c.Previous(h, "three") == "two");
        CHECK(c.Previous(h, "two") == "one");
        CHECK(c.Previous(h, "one") == std::nullopt);
        CHECK(c.Next(h) == "two");
        CHECK(c.Next(h) == "three");
        CHECK(c.Next(h) == "draft");
        CHECK(!c.IsNavigating());
        CHECK(c.Next(h) == std::nullopt);
        CHECK(c.Previous(h, "draft 2") == "three");
    }
    SECTION("Reset forgets the position and the draft")
    {
        h.Add("one");
        CHECK(c.Previous(h, "draft") == "one");
        c.Reset();
        CHECK(c.Next(h) == std::nullopt);
        CHECK(c.Previous(h, "") == "one");
        CHECK(c.Next(h) == "");
    }
    SECTION("Two cursors on one history don't disturb each other")
    {
        h.Add("one");
        h.Add("two");
        HistoryCursor other;
        CHECK(c.Previous(h, "mine") == "two");
        CHECK(other.Previous(h, "theirs") == "two");
        CHECK(other.Previous(h, "two") == "one");
        CHECK(c.Previous(h, "two") == "one");
        CHECK(c.Next(h) == "two");
        CHECK(c.Next(h) == "mine");
        CHECK(other.Next(h) == "two");
        CHECK(other.Next(h) == "theirs");
    }
    SECTION("The history may shrink while navigating")
    {
        h.Add("one");
        h.Add("two");
        h.Add("three");
        CHECK(c.Previous(h, "") == "three");
        CHECK(c.Previous(h, "") == "two");
        CHECK(c.Previous(h, "") == "one");
        h.Assign({"x"});
        CHECK(c.Next(h) == "");
        CHECK(c.Previous(h, "") == "x");
        h.Assign({});
        CHECK(c.Previous(h, "") == std::nullopt);
        CHECK(c.Next(h) == "");
    }
}

TEST_CASE(PREFIX "TypedAtPrompt")
{
    TypedAtPrompt t;
    CHECK(!t.Any());
    SECTION("Text typed before the first prompt of a new shell is kept at that prompt")
    {
        t.Launched();
        t.Typed("x", true);
        t.Prompt();
        CHECK(t.Any());
        t.Typed("\r", true);
        t.Prompt();
        CHECK(!t.Any());
    }
    SECTION("Ctrl+C before the first prompt doesn't discard it")
    {
        t.Launched();
        t.Typed("x", true);
        t.Typed("\x03", true);
        t.Prompt();
        CHECK(t.Any());
        t.Typed("\x03", true); // at the prompt
        CHECK(!t.Any());
    }
    SECTION("Any key since the prompt counts, also one that changes nothing on the screen")
    {
        t.Launched();
        t.Prompt();
        CHECK(!t.Any());
        t.Typed("\x1b", true); // Escape in a vi-mode line editor
        CHECK(t.Any());
        t.Prompt();
        t.Typed("\x18", true); // the Ctrl+X prefix
        CHECK(t.Any());
        t.Typed("\x03", true);
        t.Prompt();
        t.Typed("", true);
        CHECK(!t.Any());
    }
    SECTION("Ctrl+C taken by a helper started from the prompt (e.g. fzf) keeps the line")
    {
        t.Launched();
        t.Prompt();
        t.Typed("ls ", true);
        t.Typed("\x03", true, false);
        CHECK(t.Any());
        t.Typed("\x03", true, true); // then at the prompt itself
        CHECK(!t.Any());
    }
    SECTION("Ctrl+C at the prompt discards the line; for a running program it is a key like others")
    {
        t.Launched();
        t.Prompt();
        t.Typed("ls", true);
        t.Typed("\x03", true);
        CHECK(!t.Any());
        t.Typed("\x03", false);
        CHECK(t.Any());
        t.Typed("\x03\x03", true);
        CHECK(t.Any());
    }
    SECTION("Input sent to a running program may still be queued after the next prompt")
    {
        t.Launched();
        t.Prompt();
        t.Typed("q", false);
        CHECK(t.Any());
        t.Prompt();
        CHECK(t.Any());
        t.Typed("\x03", true);
        CHECK_FALSE(t.Any());
    }
    SECTION("Text after the first line of a paste may be queued after the next prompt")
    {
        t.Launched();
        t.Prompt();
        t.Typed("echo first\necho second", true);
        t.Prompt();
        CHECK(t.Any());
        t.Typed("\x03", true);
        CHECK_FALSE(t.Any());
    }
    SECTION("A command line written only in part counts as typed text")
    {
        t.Launched();
        t.Prompt();
        t.WriteFailed();
        CHECK(t.Any());
        t.Prompt();
        CHECK(t.Any());
        t.Typed("\r", true);
        t.Prompt();
        CHECK_FALSE(t.Any());
    }
    SECTION("A prompt callback does not clear a newly started line")
    {
        t.Launched();
        t.Prompt();
        t.Typed("\r", true);
        t.Typed("echo pending; ", true);
        t.Prompt();
        CHECK(t.Any());
        t.Typed("\x03", true);
        CHECK_FALSE(t.Any());
    }
    SECTION("A new launch starts afresh")
    {
        t.Launched();
        t.Prompt();
        t.Typed("x", true);
        t.Launched();
        CHECK(!t.Any());
        t.Prompt();
        CHECK(!t.Any());
    }
}

TEST_CASE("Term Task::IsSafeForShellFeed and EscapeShellFeed block control and metacharacter injection")
{
    using nc::term::Task;

    CHECK(Task::IsSafeForShellFeed("run.sh"));
    CHECK(Task::IsSafeForShellFeed("/Users/me/My Folder/中文脚本.py"));
    CHECK(Task::IsSafeForShellFeed("a*b?{c}~#=.sh"));

    // Reject C0 controls (CR, LF, TAB, NUL, Ctrl-C, ESC), DEL, C1 controls, and Unicode line/paragraph separators.
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\nid.sh"));
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\rid.sh"));
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\tid.sh"));
    CHECK_FALSE(Task::IsSafeForShellFeed(std::string_view{"evil\0id.sh", 10}));
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\x03id.sh"));
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\x1b[31m.sh"));
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\x7f.sh"));
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\xC2\x85id.sh"));
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\xE2\x80\xA8id.sh"));
    CHECK_FALSE(Task::IsSafeForShellFeed("evil\xE2\x80\xA9id.sh"));

    // EscapeShellFeed strips control sequences so it can never split lines or emit PTY controls.
    CHECK(Task::EscapeShellFeed("a.sh\nrm -rf ~\r\x03\x1b") == "a.shrm\\ -rf\\ \\~");
    CHECK(Task::EscapeShellFeed("x\xC2\x85y\xE2\x80\xA8z\xE2\x80\xA9w") == "xyzw");
    // Escapes glob, brace, tilde, comment, assignment, and history expansion metacharacters.
    CHECK(Task::EscapeShellFeed("a*b?c{d}e~f#g=h^i!j") == "a\\*b\\?c\\{d\\}e\\~f\\#g\\=h\\^i\\!j");
}

TEST_CASE("ExecuteInTerminal::HasQuarantineAttribute detects quarantined files and symlinks")
{
    using nc::panel::actions::HasQuarantineAttribute;

    const TempTestDir tmp;
    const std::filesystem::path script = tmp.directory / "tool";
    {
        std::ofstream out(script);
        out << "#!/bin/sh\necho ok\n";
    }
    REQUIRE(chmod(script.c_str(), 0755) == 0);

    CHECK_FALSE(HasQuarantineAttribute(script));

    const std::string qval = "0081;65000000;Safari;";
    REQUIRE(setxattr(script.c_str(), "com.apple.quarantine", qval.data(), qval.size(), 0, 0) == 0);
    CHECK(HasQuarantineAttribute(script));

    // Symlink pointing to a quarantined target must also be reported as quarantined.
    const std::filesystem::path link_to_q = tmp.directory / "link_to_q";
    REQUIRE(symlink(script.c_str(), link_to_q.c_str()) == 0);
    CHECK(HasQuarantineAttribute(link_to_q));

    // Removing quarantine from target clears both target and unquarantined symlink.
    REQUIRE(removexattr(script.c_str(), "com.apple.quarantine", 0) == 0);
    CHECK_FALSE(HasQuarantineAttribute(script));
    CHECK_FALSE(HasQuarantineAttribute(link_to_q));

    // A quarantined symlink pointing to a clean target must still be reported as quarantined.
    REQUIRE(setxattr(link_to_q.c_str(), "com.apple.quarantine", qval.data(), qval.size(), 0, XATTR_NOFOLLOW) == 0);
    CHECK(HasQuarantineAttribute(link_to_q));
}

TEST_CASE("ExecuteInTerminal::CanExecute enforces effective execute bit and safe paths")
{
    using nc::panel::actions::ExecuteInTerminal;

    const TempTestDir tmp;
    nc::utility::NativeFSManagerImpl fs_man;
    nc::utility::FSEventsFileUpdateImpl fsevents;
    const auto host = std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents);

    auto make_file = [](const std::filesystem::path &_p, mode_t _mode) {
        std::ofstream out(_p);
        out << "#!/bin/sh\n";
        out.close();
        REQUIRE(chmod(_p.c_str(), _mode) == 0);
    };

    const auto fetch_item = [&](const std::filesystem::path &_dir, const std::string &_name) {
        const auto items = host->FetchFlexibleListingItems(_dir.native(), {1, _name}, nc::vfs::Flags::None);
        REQUIRE(items.has_value());
        REQUIRE(items->size() == 1);
        return items->front();
    };

    make_file(tmp.directory / "exec_tool", 0755);
    make_file(tmp.directory / "plain_file", 0644);
    make_file(tmp.directory / "other_exec_only", 0001);
    make_file(tmp.directory / "evil\ninject", 0755);
    REQUIRE(mkdir((tmp.directory / "subdir").c_str(), 0755) == 0);

    const std::filesystem::path bad_dir = tmp.directory / "dir\nbreak";
    REQUIRE(mkdir(bad_dir.c_str(), 0755) == 0);
    make_file(bad_dir / "exec_tool", 0755);

    CHECK(ExecuteInTerminal::CanExecute(fetch_item(tmp.directory, "exec_tool")));
    CHECK_FALSE(ExecuteInTerminal::CanExecute(fetch_item(tmp.directory, "plain_file")));
    if( geteuid() != 0 )
        CHECK_FALSE(ExecuteInTerminal::CanExecute(fetch_item(tmp.directory, "other_exec_only")));
    CHECK_FALSE(ExecuteInTerminal::CanExecute(fetch_item(tmp.directory, "subdir")));
    CHECK_FALSE(ExecuteInTerminal::CanExecute(fetch_item(tmp.directory, "evil\ninject")));
    CHECK_FALSE(ExecuteInTerminal::CanExecute(fetch_item(bad_dir, "exec_tool")));

    // Restore permissions on other_exec_only so TempTestDir cleanup removes it cleanly.
    chmod((tmp.directory / "other_exec_only").c_str(), 0644);
}

#undef PREFIX
