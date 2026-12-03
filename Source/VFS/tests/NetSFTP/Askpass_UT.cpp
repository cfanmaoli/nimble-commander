// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "../Tests.h"
#include "../../source/NetSFTP/Askpass.h"
#include <spawn.h>
#include <csignal>
#include <functional>
#include <sys/wait.h>
#include <atomic>
#include <future>
#include <mutex>
#include <thread>

#define PREFIX "nc::vfs::sftp::Askpass "

extern char **environ; // NOLINT

namespace SFTPAskpassTests {

using namespace nc::vfs::sftp;

struct HelperResult {
    int exit_code = -1;
    std::string output;
};

// Starts the askpass helper the way ssh does: SSH_ASKPASS with the prompt as the only argument.
static HelperResult RunHelper(const std::vector<std::string> &_env, const std::string &_prompt)
{
    std::vector<std::string> env_storage;
    for( char **e = environ; e && *e; ++e )
        env_storage.emplace_back(*e);
    env_storage.insert(env_storage.end(), _env.begin(), _env.end());
    std::vector<char *> envp;
    envp.reserve(env_storage.size() + 1);
    for( auto &e : env_storage )
        envp.push_back(e.data());
    envp.push_back(nullptr);

    std::string helper;
    for( const auto &e : _env )
        if( e.starts_with("SSH_ASKPASS=") )
            helper = e.substr(12);
    REQUIRE(!helper.empty());
    std::string prompt = _prompt;
    char *argv[] = {helper.data(), prompt.data(), nullptr};

    int out[2];
    REQUIRE(pipe(out) == 0);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, out[0]);
    pid_t pid = -1;
    const int rc = posix_spawn(&pid, helper.c_str(), &actions, nullptr, argv, envp.data());
    posix_spawn_file_actions_destroy(&actions);
    close(out[1]);
    REQUIRE(rc == 0);

    HelperResult result;
    char buf[256];
    ssize_t n = 0;
    while( (n = read(out[0], buf, sizeof(buf))) > 0 )
        result.output.append(buf, static_cast<size_t>(n));
    close(out[0]);
    int status = 0;
    waitpid(pid, &status, 0);
    result.exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    return result;
}

TEST_CASE(PREFIX "classification of prompts")
{
    using enum PromptCategory;
    const auto category = [](std::string_view _p) { return ClassifyPrompt(_p).category; };

    // OpenSSH's password authentication
    CHECK(category("user1@127.0.0.1's password: ") == Password);
    CHECK(ClassifyPrompt("user1@127.0.0.1's password: ").login == "user1@127.0.0.1");
    // keyboard-interactive, the question comes from the server
    CHECK(category("(user@host) Password: ") == Password);
    CHECK(ClassifyPrompt("(user@host) Password: ").login == "user@host");
    CHECK(category("(user@host) Password for user@EXAMPLE.ORG: ") == Password);
    // one-time codes and the like are never the stored password
    CHECK(category("(user@host) Verification code: ") == Other);
    CHECK(category("(user@host) One-time password (OATH) for `user': ") == Other);
    CHECK(category("(user@host) OTP password: ") == Other);
    CHECK(category("(user@host) Token password: ") == Other);
    CHECK(category("(user@host) Duo two-factor login for user\n\nPasscode or option (1-3): ") == Other);
    CHECK(category("Verification code: ") == Other);
    CHECK(category("Password: ") == Other); // no idea who asks
    // second factors and confirmations that mention a password
    CHECK(category("(user@host) 2FA password: ") == Other);
    CHECK(category("(user@host) MFA password: ") == Other);
    CHECK(category("(user@host) Second password: ") == Other);
    CHECK(category("(user@host) Temporary password: ") == Other);
    CHECK(category("(user@host) Confirm password: ") == Other);
    CHECK(category("(user@host) Repeat password: ") == Other);
    CHECK(category("(user@host) Password again: ") == Other);
    // ...but not because of an account name
    CHECK(category("(mfarmer@host) Password for mfarmer@EXAMPLE.ORG: ") == Password);
    CHECK(category("(newton@second.example) Password for newton@SECOND.EXAMPLE: ") == Password);
    // expired passwords
    CHECK(category("Enter user@host's old password: ") == Other);
    CHECK(category("Enter user@host's new password: ") == Other);
    CHECK(category("Retype user@host's new password: ") == Other);
    CHECK(category("(user@host) Current password: ") == Other);
    CHECK(category("(user@host) New password: ") == Other);
    CHECK(category("(user@host) Retype new password: ") == Other);
    CHECK(category("(user@host) You are required to change your password immediately (administrator enforced)\n"
                   "Current password: ") == Other);
    // security keys
    CHECK(category("Enter PIN for ED25519-SK key /Users/u/.ssh/id_ed25519_sk: ") == Other);
    // key passphrases
    CHECK(category("Enter passphrase for key '/Users/u/.ssh/id_ed25519': ") == KeyPassphrase);
    CHECK(ClassifyPrompt("Enter passphrase for key '/Users/u/.ssh/id_ed25519': ").keypath ==
          "/Users/u/.ssh/id_ed25519");
    // yes/no questions
    CHECK(category("The authenticity of host '[127.0.0.1]:9022 ([127.0.0.1]:9022)' can't be established.\n"
                   "ED25519 key fingerprint is SHA256:abc.\n"
                   "This key is not known by any other names.\n"
                   "Are you sure you want to continue connecting (yes/no/[fingerprint])? ") == HostKey);
    CHECK(category("Warning: the ED25519 host key for 'h' differs from the key for the IP address '1.2.3.4'\n"
                   "Are you sure you want to continue connecting (yes/no)? ") == HostKey);
    CHECK(category("Accept updated hostkeys? (yes/no): ") == YesNo);
    CHECK(category("Do you want a password (yes/no)? ") == YesNo);
}

TEST_CASE(PREFIX "key paths in passphrase prompts")
{
    CHECK(KeyPathMatches("/Users/u/.ssh/id", "/Users/u/.ssh/id"));
    CHECK(!KeyPathMatches("/Users/u/.ssh/id_other", "/Users/u/.ssh/id"));
    CHECK(!KeyPathMatches("/Users/u/.ssh/id", "/Users/u/.ssh/id_rsa"));
    CHECK(!KeyPathMatches("", ""));
    // ssh prints at most 100 characters
    const std::string long_path = "/Users/u/" + std::string(120, 'k');
    CHECK(KeyPathMatches(long_path.substr(0, 100), long_path));
    CHECK(!KeyPathMatches(long_path.substr(0, 99), long_path));
    CHECK(!KeyPathMatches(long_path.substr(0, 100),
                          "/Users/u/" + std::string(80, 'k') + "/other" + std::string(40, 'k')));
}

namespace {

// Plays the user: counts the questions and answers them as configured.
struct FakeUser {
    std::mutex lock;
    std::vector<std::string> asked;
    std::optional<std::string> reply = "typed";

    AskpassHandler Handler()
    {
        return [this](const AskpassRequest &_r) -> std::optional<std::string> {
            const auto guard = std::lock_guard{lock};
            asked.push_back(_r.prompt);
            return reply;
        };
    }
};

AskpassRequest Request(std::string _prompt, int _attempt = 1, bool _from_destination = true)
{
    AskpassRequest r;
    r.prompt = std::move(_prompt);
    r.attempt = _attempt;
    r.from_destination = _from_destination;
    return r;
}

} // namespace

TEST_CASE(PREFIX "the stored password answers only the destination's password prompt")
{
    FakeUser user;
    AskpassResponder responder{{.stored = "pw", .keypath = "", .user = "", .ask = user.Handler()}};

    CHECK(responder.Answer(Request("joe@example.com's password: ")) == "pw");
    CHECK(responder.Answer(Request("(joe@example.com) Password: ")) == "pw");
    CHECK(user.asked.empty());

    // a ProxyJump hop's ssh asks the same way, but isn't the destination
    CHECK(responder.Answer(Request("joe@jump.example.com's password: ", 1, false)) == "typed");
    // a second attempt means that the stored password was rejected
    CHECK(responder.Answer(Request("bob@example.com's password: ", 2)) == "typed");
    // one-time codes, password changes and passphrases never get it
    CHECK(responder.Answer(Request("(joe@example.com) Verification code: ")) == "typed");
    CHECK(responder.Answer(Request("Enter joe@example.com's new password: ")) == "typed");
    CHECK(responder.Answer(Request("Enter passphrase for key '/k': ")) == "typed");
    CHECK(user.asked.size() == 5);
}

TEST_CASE(PREFIX "a configured user must match the prompt")
{
    FakeUser user;
    AskpassResponder responder{{.stored = "pw", .keypath = "", .user = "joe", .ask = user.Handler()}};
    CHECK(responder.Answer(Request("joe@h's password: ")) == "pw");
    CHECK(responder.Answer(Request("joel@h's password: ")) == "typed");
    CHECK(responder.Answer(Request("(root@h) Password: ")) == "typed");
}

TEST_CASE(PREFIX "the stored passphrase answers only the configured key's prompt")
{
    FakeUser user;
    AskpassResponder responder{{.stored = "phrase", .keypath = "/Users/u/.ssh/id", .user = "", .ask = user.Handler()}};
    CHECK(responder.Answer(Request("Enter passphrase for key '/Users/u/.ssh/id': ")) == "phrase");
    CHECK(responder.Answer(Request("Enter passphrase for key '/Users/u/.ssh/other': ")) == "typed");
    // never sent to the server as a password
    CHECK(responder.Answer(Request("u@h's password: ")) == "typed");
    CHECK(user.asked.size() == 2);
}

TEST_CASE(PREFIX "typed passwords are replayed, one-time codes are not")
{
    FakeUser user;
    AskpassResponder responder{{.stored = "", .keypath = "", .user = "", .ask = user.Handler()}};

    user.reply = "secret1";
    CHECK(responder.Answer(Request("joe@h's password: ")) == "secret1");
    user.reply = "other";
    CHECK(responder.Answer(Request("joe@h's password: ")) == "secret1");  // another ssh process, same question
    CHECK(responder.Answer(Request("joe@h's password: ", 2)) == "other"); // the remembered one was wrong
    CHECK(responder.Answer(Request("bob@h's password: ")) == "other");    // another question

    user.reply = "123456";
    CHECK(responder.Answer(Request("(joe@h) Verification code: ")) == "123456");
    user.reply = "654321";
    CHECK(responder.Answer(Request("(joe@h) Verification code: ")) == "654321");
    user.reply = "newpw";
    CHECK(responder.Answer(Request("Enter joe@h's new password: ")) == "newpw");
    user.reply = "x";
    CHECK(responder.Answer(Request("Enter joe@h's new password: ")) == "x");
    CHECK(user.asked.size() == 7);
}

TEST_CASE(PREFIX "a rejected typed password is forgotten even when the retry is cancelled")
{
    FakeUser user;
    AskpassResponder responder{{.stored = "", .keypath = "", .user = "", .ask = user.Handler()}};

    user.reply = "mistyped";
    CHECK(responder.Answer(Request("joe@h's password: ")) == "mistyped");
    user.reply = std::nullopt; // ssh asks again, the user cancels
    AskpassRequest retry = Request("joe@h's password: ", 2);
    retry.rejected = "mistyped";
    CHECK(responder.Answer(retry) == std::nullopt);
    user.reply = "right";
    CHECK(responder.Answer(Request("joe@h's password: ")) == "right"); // a later ssh process: asked, not replayed
    CHECK(user.asked.size() == 3);
}

TEST_CASE(PREFIX "a late rejection gets the replacement instead of asking again")
{
    FakeUser user;
    AskpassResponder responder{{.stored = "", .keypath = "", .user = "", .ask = user.Handler()}};

    // two ssh processes got the same wrong password; the first one's retry is answered correctly
    user.reply = "wrong";
    CHECK(responder.Answer(Request("joe@h's password: ")) == "wrong");
    CHECK(responder.Answer(Request("joe@h's password: ")) == "wrong");
    user.reply = "right";
    AskpassRequest first_retry = Request("joe@h's password: ", 2);
    first_retry.rejected = "wrong";
    CHECK(responder.Answer(first_retry) == "right");
    // The second one's rejection arrives later. It should get the replacement without asking.
    user.reply = std::nullopt;
    AskpassRequest second_retry = Request("joe@h's password: ", 2);
    second_retry.rejected = "wrong";
    CHECK(responder.Answer(second_retry) == "right");
    // the newer answer is still offered
    CHECK(responder.Answer(Request("joe@h's password: ")) == "right");
    CHECK(user.asked.size() == 2);
}

TEST_CASE(PREFIX "answers for hops with identical prompts are not replayed")
{
    FakeUser user;
    AskpassResponder responder{{.stored = "", .keypath = "", .user = "", .ask = user.Handler()}};
    // Two hops and the destination can print the same login, e.g. when they use different ports.
    const auto hop = Request("joe@10.0.0.1's password: ", 1, false);
    user.reply = "hop password";
    CHECK(responder.Answer(hop) == "hop password");
    user.reply = "second hop password";
    CHECK(responder.Answer(hop) == "second hop password");
    user.reply = "destination password";
    CHECK(responder.Answer(Request("joe@10.0.0.1's password: ", 1, true)) == "destination password");
    user.reply = "unused";
    CHECK(responder.Answer(Request("joe@10.0.0.1's password: ", 1, true)) == "destination password");
    CHECK(user.asked.size() == 3);
}

TEST_CASE(PREFIX "a non-interactive question gets only what is stored")
{
    FakeUser user;
    AskpassResponder responder{{.stored = "pw", .keypath = "", .user = "", .ask = user.Handler()}};
    AskpassRequest r = Request("joe@h's password: ");
    r.interactive = false;
    CHECK(responder.Answer(r) == "pw");
    r.attempt = 2;
    CHECK(responder.Answer(r) == std::nullopt);
    CHECK(user.asked.empty());
}

TEST_CASE(PREFIX "concurrent questions are asked one at a time and answered once")
{
    std::atomic_int calls = 0;
    std::atomic_int concurrent = 0;
    std::atomic_int max_concurrent = 0;
    AskpassResponder responder{{.stored = "",
                                .keypath = "",
                                .user = "",
                                .ask = [&](const AskpassRequest &) -> std::optional<std::string> {
                                    ++calls;
                                    max_concurrent = std::max(max_concurrent.load(), ++concurrent);
                                    std::this_thread::sleep_for(std::chrono::milliseconds{50});
                                    --concurrent;
                                    return "pw";
                                },
                                .poll = std::chrono::milliseconds{5}}};
    std::vector<std::thread> threads;
    threads.reserve(4);
    std::atomic_int answered = 0;
    for( int i = 0; i < 4; ++i )
        threads.emplace_back([&] {
            if( responder.Answer(Request("joe@h's password: ")) == "pw" )
                ++answered;
        });
    for( auto &t : threads )
        t.join();
    CHECK(answered == 4);
    CHECK(calls == 1);
    CHECK(max_concurrent == 1);
}

TEST_CASE(PREFIX "a question waiting for another one is dropped when abandoned")
{
    std::atomic_bool release = false;
    std::atomic_bool first_asking = false;
    AskpassResponder responder{{.stored = "",
                                .keypath = "",
                                .user = "",
                                .ask = [&](const AskpassRequest &) -> std::optional<std::string> {
                                    first_asking = true;
                                    while( !release )
                                        std::this_thread::sleep_for(std::chrono::milliseconds{1});
                                    return "pw";
                                },
                                .poll = std::chrono::milliseconds{5}}};
    std::thread first([&] { responder.Answer(Request("joe@h's password: ")); });
    while( !first_asking )
        std::this_thread::sleep_for(std::chrono::milliseconds{1});

    AskpassRequest second = Request("(joe@h) Verification code: ");
    std::atomic_bool abandoned = false;
    second.abandoned = [&] { return abandoned.load(); };
    auto result = std::async(std::launch::async, [&] { return responder.Answer(second); });
    CHECK(result.wait_for(std::chrono::milliseconds{50}) == std::future_status::timeout);
    abandoned = true;
    const bool returned = result.wait_for(std::chrono::seconds{5}) == std::future_status::ready;
    release = true;
    first.join();
    REQUIRE(returned);
    CHECK(result.get() == std::nullopt);
}

TEST_CASE(PREFIX "a secret travels over the socket and is printed for ssh")
{
    std::vector<AskpassRequest> requests;
    std::mutex lock;
    auto setup = PrepareAskpass(
        [&](const AskpassRequest &_r) -> std::optional<std::string> {
            const auto guard = std::lock_guard{lock};
            requests.push_back(_r);
            return "s3cret with spaces";
        },
        "my-host",
        true);
    REQUIRE(setup);
    setup->process_started(getpid()); // the test runner plays ssh
    // the secret is nowhere in the environment
    for( const auto &e : setup->environment )
        CHECK(!e.contains("s3cret"));
    CHECK(std::ranges::find(setup->environment, "SSH_ASKPASS_REQUIRE=force") != setup->environment.end());

    const HelperResult r1 = RunHelper(setup->environment, "Password: ");
    CHECK(r1.exit_code == 0);
    CHECK(r1.output == "s3cret with spaces\n");
    const HelperResult r2 = RunHelper(setup->environment, "Password: ");
    CHECK(r2.output == "s3cret with spaces\n");

    REQUIRE(requests.size() == 2);
    CHECK(requests[0].prompt == "Password: ");
    CHECK(requests[0].destination == "my-host");
    CHECK(requests[0].attempt == 1);
    CHECK(requests[0].interactive);
    CHECK(requests[0].kind == AskpassRequest::Kind::Secret);
    CHECK(requests[1].attempt == 2);
}

TEST_CASE(PREFIX "a declined question makes the helper fail")
{
    auto setup = PrepareAskpass([](const AskpassRequest &) { return std::nullopt; }, "h", false);
    REQUIRE(setup);
    setup->process_started(getpid()); // the test runner plays ssh
    const HelperResult r = RunHelper(setup->environment, "Password: ");
    CHECK(r.exit_code == 1);
    CHECK(r.output.empty());
}

TEST_CASE(PREFIX "a wrong or expired token is refused")
{
    std::atomic_int calls = 0;
    auto setup = PrepareAskpass(
        [&](const AskpassRequest &) -> std::optional<std::string> {
            ++calls;
            return "x";
        },
        "h",
        true);
    REQUIRE(setup);

    std::vector<std::string> forged = setup->environment;
    for( auto &e : forged )
        if( e.starts_with("NC_SFTP_ASKPASS_TOKEN=") )
            e = "NC_SFTP_ASKPASS_TOKEN=" + std::string(32, '0');
    const HelperResult r1 = RunHelper(forged, "Password: ");
    CHECK(r1.exit_code == 1);
    CHECK(r1.output.empty());

    const std::vector<std::string> env = setup->environment;
    setup->keepalive.reset(); // the ssh process is gone
    const HelperResult r2 = RunHelper(env, "Password: ");
    CHECK(r2.exit_code == 1);
    CHECK(calls == 0);
}

TEST_CASE(PREFIX "confirmations are answered by the exit status")
{
    std::atomic_bool accept = true;
    std::atomic_bool all_confirm = true;
    auto setup = PrepareAskpass(
        [&](const AskpassRequest &_r) -> std::optional<std::string> {
            if( _r.kind != AskpassRequest::Kind::Confirm )
                all_confirm = false;
            return accept ? std::optional<std::string>{""} : std::nullopt;
        },
        "h",
        true);
    REQUIRE(setup);
    setup->process_started(getpid()); // the test runner plays ssh
    std::vector<std::string> env = setup->environment;
    env.emplace_back("SSH_ASKPASS_PROMPT=confirm");
    const HelperResult yes = RunHelper(env, "Allow use of key?");
    CHECK(yes.exit_code == 0);
    CHECK(yes.output.empty());
    accept = false;
    const HelperResult no = RunHelper(env, "Allow use of key?");
    CHECK(no.exit_code == 1);
    CHECK(all_confirm);
}

namespace {

// Starts the helper without waiting for it.
struct RunningHelper {
    pid_t pid = -1;
    int exit_code = -1;

    RunningHelper(const std::vector<std::string> &_env, const std::string &_prompt)
    {
        std::vector<std::string> env_storage;
        for( char **e = environ; e && *e; ++e )
            env_storage.emplace_back(*e);
        env_storage.insert(env_storage.end(), _env.begin(), _env.end());
        std::vector<char *> envp;
        envp.reserve(env_storage.size() + 1);
        for( auto &e : env_storage )
            envp.push_back(e.data());
        envp.push_back(nullptr);
        std::string helper = AskpassHelperPath();
        std::string prompt = _prompt;
        char *argv[] = {helper.data(), prompt.data(), nullptr};
        REQUIRE(posix_spawn(&pid, helper.c_str(), nullptr, nullptr, argv, envp.data()) == 0);
    }

    // true if the helper has exited within the timeout
    bool Wait(std::chrono::milliseconds _timeout)
    {
        const auto deadline = std::chrono::steady_clock::now() + _timeout;
        while( std::chrono::steady_clock::now() < deadline ) {
            int status = 0;
            if( waitpid(pid, &status, WNOHANG) == pid ) {
                exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
                pid = -1;
                return true;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds{5});
        }
        return false;
    }

    ~RunningHelper()
    {
        if( pid > 0 ) {
            kill(pid, SIGKILL);
            waitpid(pid, nullptr, 0);
        }
    }
};

bool WaitFor(const std::function<bool()> &_condition, std::chrono::milliseconds _timeout = std::chrono::seconds{5})
{
    const auto deadline = std::chrono::steady_clock::now() + _timeout;
    while( !_condition() ) {
        if( std::chrono::steady_clock::now() >= deadline )
            return false;
        std::this_thread::sleep_for(std::chrono::milliseconds{2});
    }
    return true;
}

} // namespace

TEST_CASE(PREFIX "questions are attributed to the ssh process they come from")
{
    std::mutex lock;
    std::vector<bool> from_destination;
    auto setup = PrepareAskpass(
        [&](const AskpassRequest &_r) -> std::optional<std::string> {
            const auto guard = std::lock_guard{lock};
            from_destination.push_back(_r.from_destination);
            return "x";
        },
        "h",
        true);
    REQUIRE(setup);
    REQUIRE(setup->process_started);

    // nothing started yet: whoever asks isn't the destination's ssh
    CHECK(RunHelper(setup->environment, "Password: ").exit_code == 0);
    // here the test runner plays ssh and is the parent of the helper
    setup->process_started(getpid());
    CHECK(RunHelper(setup->environment, "Password: ").exit_code == 0);
    // another process, e.g. a ProxyJump hop's ssh started by the destination's one
    setup->process_started(getpid() + 1);
    CHECK(RunHelper(setup->environment, "Password: ").exit_code == 0);

    CHECK(from_destination == std::vector<bool>{false, true, false});
}

TEST_CASE(PREFIX "a question asked before ssh's process ID is recorded is still the destination's")
{
    std::atomic_bool from_destination = false;
    auto setup = PrepareAskpass(
        [&](const AskpassRequest &_r) -> std::optional<std::string> {
            from_destination = _r.from_destination;
            return "x";
        },
        "h",
        true);
    REQUIRE(setup);
    RunningHelper helper(setup->environment, "Password: ");
    std::this_thread::sleep_for(std::chrono::milliseconds{50});
    setup->process_started(getpid()); // recorded after the helper has connected
    REQUIRE(helper.Wait(std::chrono::seconds{5}));
    CHECK(helper.exit_code == 0);
    CHECK(from_destination);
}

TEST_CASE(PREFIX "a question is abandoned when its ssh process goes away")
{
    std::atomic_bool asking = false;
    std::atomic_bool saw_abandoned = false;
    auto setup = PrepareAskpass(
        [&](const AskpassRequest &_r) -> std::optional<std::string> {
            asking = true;
            const bool abandoned = WaitFor([&] { return _r.IsAbandoned(); });
            saw_abandoned = abandoned;
            return "too late";
        },
        "h",
        true);
    REQUIRE(setup);
    setup->process_started(getpid()); // the test runner plays ssh
    RunningHelper helper(setup->environment, "Password: ");
    REQUIRE(WaitFor([&] { return asking.load(); }));
    CHECK(setup->prompt_active());
    setup->keepalive.reset(); // e.g. the connection was cancelled
    REQUIRE(helper.Wait(std::chrono::seconds{5}));
    CHECK(saw_abandoned);
    CHECK(helper.exit_code == 1); // the late answer isn't passed on
}

TEST_CASE(PREFIX "a notice lasts until ssh terminates the helper")
{
    std::atomic_bool showing = false;
    std::atomic_bool ended = false;
    std::atomic_bool was_notice = false;
    auto setup = PrepareAskpass(
        [&](const AskpassRequest &_r) -> std::optional<std::string> {
            was_notice = _r.kind == AskpassRequest::Kind::Notice;
            showing = true;
            ended = WaitFor([&] { return _r.IsAbandoned(); }, std::chrono::seconds{10});
            showing = false;
            return std::nullopt;
        },
        "h",
        true);
    REQUIRE(setup);
    setup->process_started(getpid()); // the test runner plays ssh
    std::vector<std::string> env = setup->environment;
    env.emplace_back("SSH_ASKPASS_PROMPT=none");
    RunningHelper helper(env, "Confirm user presence for key ED25519-SK SHA256:abc");
    REQUIRE(WaitFor([&] { return showing.load(); }));
    // ssh keeps the notice up while it waits for the touch
    CHECK(!helper.Wait(std::chrono::milliseconds{100}));
    CHECK(showing);
    // then ends it, see notify_complete() in OpenSSH's readpass.c
    kill(helper.pid, SIGTERM);
    REQUIRE(helper.Wait(std::chrono::seconds{5}));
    REQUIRE(WaitFor([&] { return !showing.load(); }));
    CHECK(ended);
    CHECK(was_notice);
}

TEST_CASE(PREFIX "without a helper executable ssh is told not to ask")
{
    const std::string helper = AskpassHelperPath();
    REQUIRE(!helper.empty()); // the test runner registers itself
    SetAskpassHelperPath("");
    auto setup = PrepareAskpass([](const AskpassRequest &) { return std::optional<std::string>{"x"}; }, "h", true);
    SetAskpassHelperPath(helper);
    REQUIRE(setup);
    CHECK(setup->environment == std::vector<std::string>{"SSH_ASKPASS_REQUIRE=never"});
}

} // namespace SFTPAskpassTests

#undef PREFIX
