// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "OpenSSHSession.h"
#include <chrono>
#include <functional>
#include <mutex>
#include <unordered_map>
#include <memory>
#include <optional>
#include <string>

// Routing of ssh's questions (passwords, key passphrases, one-time codes, host key confirmations) to the
// application. ssh runs with SSH_ASKPASS_REQUIRE=force and SSH_ASKPASS pointing at an executable that, when
// started with NC_SFTP_ASKPASS_SOCKET in its environment, acts as a tiny helper: it connects to a Unix socket
// in a private (0700) directory owned by the application, presents a one-time token that identifies the ssh
// process, forwards the prompt and prints the answer for ssh. Secrets never appear in argv or the environment.
namespace nc::vfs::sftp {

struct AskpassRequest {
    enum class Kind : uint8_t {
        Secret = 0,  // a password, a passphrase, a one-time code or a yes/no question asked as text
        Confirm = 1, // SSH_ASKPASS_PROMPT=confirm: answered by accepting or declining
        Notice = 2   // SSH_ASKPASS_PROMPT=none: informational, e.g. "touch your security key"
    };
    Kind kind = Kind::Secret;
    std::string prompt;      // as printed by ssh, not necessarily valid UTF-8
    std::string destination; // the server as the user specified it
    int attempt = 1;         // how many times this ssh process has asked this exact question
    std::string rejected;    // on a later attempt, what this ssh process was answered the previous time
    bool interactive = true; // false when nobody may be asked, e.g. the connection was started on the main thread

    // True when the question comes from the ssh process started for the destination itself, and not from another
    // one it started in turn, e.g. the ssh of a ProxyJump hop. Only such questions get the stored secret.
    bool from_destination = false;

    // Returns true once the answer isn't needed any longer: ssh has gone, the connection failed or was cancelled,
    // or the helper was terminated (that's how ssh ends a Notice). A handler that waits for the user polls it and
    // gives up. It may be called from any thread, but only while the handler runs.
    std::function<bool()> abandoned;

    [[nodiscard]] bool IsAbandoned() const;
};

// What a question from ssh is about, as far as stored and remembered answers are concerned.
enum class PromptCategory : uint8_t {
    Password,      // "user@host's password: " or keyboard-interactive "(user@host) Password: "
    KeyPassphrase, // "Enter passphrase for key '<path>': ", asked by ssh to decrypt a local key
    HostKey,       // "Are you sure you want to continue connecting (yes/no/[fingerprint])? "
    YesNo,         // another question answered with "yes" or "no", e.g. "Accept updated hostkeys? (yes/no): "
    Other          // anything else, e.g. one-time and verification codes, PINs, password changes
};

struct PromptClassification {
    PromptCategory category = PromptCategory::Other;
    std::string login;   // Password: "user@host" as printed by ssh
    std::string keypath; // KeyPassphrase: the path as printed by ssh, which cuts it after 100 characters
};

[[nodiscard]] PromptClassification ClassifyPrompt(std::string_view _prompt);

// True when the key path printed in a passphrase prompt denotes the configured key file.
[[nodiscard]] bool KeyPathMatches(std::string_view _printed, std::string_view _configured);

// Answers a single question. std::nullopt declines it, which makes ssh fail the corresponding step.
// For Kind::Confirm any value accepts.
using AskpassHandler = std::function<std::optional<std::string>(const AskpassRequest &_request)>;

// The application's way of asking the user. Without it, only stored passwords are used.
// The handler is invoked on a background thread and may block until the user answers.
void SetInteractiveAskpassHandler(AskpassHandler _handler);
AskpassHandler InteractiveAskpassHandler();

// The executable started by ssh as SSH_ASKPASS. There is none by default, and then ssh can't ask anything.
// An executable that calls AskpassHelperMain() early in main() when IsAskpassHelperInvocation() returns true
// registers itself with UseThisExecutableAsAskpassHelper().
void SetAskpassHelperPath(std::string _path);
std::string AskpassHelperPath();
void UseThisExecutableAsAskpassHelper();

[[nodiscard]] bool IsAskpassHelperInvocation() noexcept;
int AskpassHelperMain(int _argc, char *_argv[]);

// Prepares the askpass environment for one ssh process. _responder answers its questions for as long as
// the returned AskpassSetup::keepalive exists. Without a helper executable ssh is told not to ask at all.
std::expected<AskpassSetup, Error>
PrepareAskpass(AskpassHandler _responder, std::string _destination, bool _interactive);

// Answers the questions of all ssh processes of one connection.
// - The stored secret is offered once per process: a password only to a password prompt of the destination's own
//   ssh process (and for the configured user, if any), a key passphrase only to the passphrase prompt for the
//   configured key file. One-time codes, password changes and everything else are never answered automatically.
// - Otherwise the user is asked via the interactive handler, one question at a time. Typed passwords and
//   passphrases for the destination are kept in memory and replayed for the same question. Hop answers and other
//   answers are never remembered, since separate hops may print the same prompt.
class AskpassResponder
{
public:
    struct Config {
        std::string stored;  // the saved password, or the key passphrase if keypath is set
        std::string keypath; // the configured key file, empty if left to ssh
        std::string user;    // the configured user, empty if left to ssh
        AskpassHandler ask;  // asks the user; empty: InteractiveAskpassHandler() at the time of asking
        std::chrono::milliseconds poll = std::chrono::milliseconds{100}; // how often a waiting question is checked
    };

    explicit AskpassResponder(Config _config);
    AskpassResponder(const AskpassResponder &) = delete;
    AskpassResponder &operator=(const AskpassResponder &) = delete;

    std::optional<std::string> Answer(const AskpassRequest &_request);

    // True if the stored secret may answer this question.
    [[nodiscard]] bool StoredSecretAnswers(const AskpassRequest &_request,
                                           const PromptClassification &_class) const noexcept;

    // True for questions whose typed answer is remembered and replayed for the same question.
    [[nodiscard]] static bool IsRememberable(const PromptClassification &_class) noexcept;

private:
    std::optional<std::string> Remembered(const AskpassRequest &_request);

    Config m_Config;
    std::mutex m_Lock;
    std::unordered_map<std::string, std::string> m_Typed; // answers the user typed, by RememberedKey(); in memory
    std::timed_mutex m_PromptLock;                        // one question to the user at a time
};

} // namespace nc::vfs::sftp
