// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Askpass.h"
#include "Errors.h"
#include <Base/algo.h>
#include <Base/CommonPaths.h>
#include <libproc.h>
#include <sys/proc_info.h>
#include <algorithm>
#include <arpa/inet.h>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <climits>
#include <csignal>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <fmt/format.h>
#include <mach-o/dyld.h>
#include <map>
#include <mutex>
#include <ranges>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <unordered_map>

namespace nc::vfs::sftp {

static constexpr const char *g_SocketEnv = "NC_SFTP_ASKPASS_SOCKET";
static constexpr const char *g_TokenEnv = "NC_SFTP_ASKPASS_TOKEN";
static constexpr std::string_view g_Magic = "NCAP1\n";
static constexpr size_t g_TokenLength = 32; // hex characters
static constexpr uint32_t g_MaxMessage = 64 * 1024;

//--------------------------------------------------------------------------------------------------
// Wire helpers, shared by the server and the helper

static bool WriteAll(int _fd, const void *_data, size_t _size) noexcept
{
    const auto *p = static_cast<const char *>(_data);
    while( _size > 0 ) {
        const ssize_t rc = write(_fd, p, _size);
        if( rc < 0 && errno == EINTR )
            continue;
        if( rc <= 0 )
            return false;
        p += rc;
        _size -= static_cast<size_t>(rc);
    }
    return true;
}

static bool ReadAll(int _fd, void *_data, size_t _size) noexcept
{
    auto *p = static_cast<char *>(_data);
    while( _size > 0 ) {
        const ssize_t rc = read(_fd, p, _size);
        if( rc < 0 && errno == EINTR )
            continue;
        if( rc <= 0 )
            return false;
        p += rc;
        _size -= static_cast<size_t>(rc);
    }
    return true;
}

static bool WriteString(int _fd, std::string_view _s) noexcept
{
    const uint32_t length = htonl(static_cast<uint32_t>(_s.size()));
    return WriteAll(_fd, &length, sizeof(length)) && WriteAll(_fd, _s.data(), _s.size());
}

static bool ReadString(int _fd, std::string &_s) noexcept
{
    uint32_t length = 0;
    if( !ReadAll(_fd, &length, sizeof(length)) )
        return false;
    length = ntohl(length);
    if( length > g_MaxMessage )
        return false;
    _s.resize(length);
    return ReadAll(_fd, _s.data(), length);
}

static void Wipe(std::string &_s) noexcept
{
    volatile char *p = _s.data();
    for( size_t i = 0; i < _s.size(); ++i )
        p[i] = 0;
    _s.clear();
}

static bool ConstantTimeEqual(std::string_view _a, std::string_view _b) noexcept
{
    if( _a.size() != _b.size() )
        return false;
    unsigned char diff = 0;
    for( size_t i = 0; i < _a.size(); ++i )
        diff |= static_cast<unsigned char>(_a[i] ^ _b[i]);
    return diff == 0;
}

//--------------------------------------------------------------------------------------------------
// Requests

static std::string Lowercase(std::string_view _s)
{
    std::string s(_s);
    std::ranges::transform(s, s.begin(), [](unsigned char _c) { return static_cast<char>(std::tolower(_c)); });
    return s;
}

bool AskpassRequest::IsAbandoned() const
{
    return abandoned && abandoned();
}

// Words in a server's keyboard-interactive question that mark something else than the account password, which
// must neither be answered with the stored password nor be remembered.
static constexpr std::string_view g_NotThePassword[] = {"one-time",
                                                        "one time",
                                                        "onetime",
                                                        "otp",
                                                        "verification",
                                                        "token",
                                                        "code",
                                                        "pin",
                                                        "passcode",
                                                        "new",
                                                        "old",
                                                        "retype",
                                                        "re-enter",
                                                        "current",
                                                        "change",
                                                        "expired",
                                                        "temporary",
                                                        "confirm",
                                                        "repeat",
                                                        "again",
                                                        "second",
                                                        "2fa",
                                                        "mfa"};

PromptClassification ClassifyPrompt(std::string_view _prompt)
{
    PromptClassification result;

    // OpenSSH's own questions, see sshconnect.c and sshconnect2.c.
    if( _prompt.contains("Are you sure you want to continue connecting (yes/no") ) {
        result.category = PromptCategory::HostKey;
        return result;
    }
    if( _prompt.contains("(yes/no") ) {
        result.category = PromptCategory::YesNo;
        return result;
    }

    // "Enter passphrase for key '%.100s': "
    constexpr std::string_view passphrase_prefix = "Enter passphrase for key '";
    constexpr std::string_view passphrase_suffix = "': ";
    if( _prompt.starts_with(passphrase_prefix) && _prompt.ends_with(passphrase_suffix) &&
        _prompt.size() > passphrase_prefix.size() + passphrase_suffix.size() ) {
        result.category = PromptCategory::KeyPassphrase;
        result.keypath = _prompt.substr(passphrase_prefix.size(),
                                        _prompt.size() - passphrase_prefix.size() - passphrase_suffix.size());
        return result;
    }

    // "%s@%s's password: ", the password authentication. The password change prompts ("Enter %s@%s's old
    // password: " etc.) have a different ending.
    constexpr std::string_view password_suffix = "'s password: ";
    if( _prompt.ends_with(password_suffix) ) {
        const std::string_view login = _prompt.substr(0, _prompt.size() - password_suffix.size());
        if( login.contains('@') && !login.contains(' ') && !login.contains('\n') ) {
            result.category = PromptCategory::Password;
            result.login = login;
            return result;
        }
    }

    // "(%s@%s) %s", a keyboard-interactive question chosen by the server, e.g. "Password: " from PAM.
    if( _prompt.starts_with('(') ) {
        if( const size_t close = _prompt.find(") "); close != std::string_view::npos ) {
            const std::string_view login = _prompt.substr(1, close - 1);
            const std::string question = Lowercase(_prompt.substr(close + 2));
            // the words are looked for outside account names, e.g. not "mfa" in "Password for mfarmer@REALM: "
            std::string words;
            for( const auto word : std::views::split(question, ' ') )
                if( !std::string_view(word).contains('@') )
                    words.append(std::string_view(word)).append(" ");
            if( login.contains('@') && question.contains("password") &&
                std::ranges::none_of(g_NotThePassword, [&](std::string_view _w) { return words.contains(_w); }) ) {
                result.category = PromptCategory::Password;
                result.login = login;
                return result;
            }
        }
    }

    return result;
}

bool KeyPathMatches(std::string_view _printed, std::string_view _configured)
{
    if( _printed.empty() || _configured.empty() )
        return false;
    std::string configured(_configured);
    if( configured.starts_with("~/") ) // ssh expands a tilde in -i
        configured = base::CommonPaths::Home() + configured.substr(2);
    if( _printed == configured )
        return true;
    // ssh prints at most 100 characters of the path
    constexpr size_t printed_max = 100;
    return _printed.size() == printed_max && configured.size() > printed_max && configured.starts_with(_printed);
}

//--------------------------------------------------------------------------------------------------
// Global settings

namespace {

struct Globals {
    std::mutex lock;
    AskpassHandler interactive;
    std::string helper_path;
};

Globals &G()
{
    [[clang::no_destroy]] static Globals globals;
    return globals;
}

std::string CurrentExecutablePath()
{
    uint32_t size = 0;
    _NSGetExecutablePath(nullptr, &size);
    std::string path(size, '\0');
    if( _NSGetExecutablePath(path.data(), &size) != 0 )
        return {};
    path.resize(strlen(path.c_str()));
    char resolved[PATH_MAX];
    if( realpath(path.c_str(), resolved) )
        return resolved;
    return path;
}

} // namespace

void SetInteractiveAskpassHandler(AskpassHandler _handler)
{
    const auto lock = std::lock_guard{G().lock};
    G().interactive = std::move(_handler);
}

AskpassHandler InteractiveAskpassHandler()
{
    const auto lock = std::lock_guard{G().lock};
    return G().interactive;
}

void SetAskpassHelperPath(std::string _path)
{
    const auto lock = std::lock_guard{G().lock};
    G().helper_path = std::move(_path);
}

std::string AskpassHelperPath()
{
    const auto lock = std::lock_guard{G().lock};
    return G().helper_path;
}

void UseThisExecutableAsAskpassHelper()
{
    SetAskpassHelperPath(CurrentExecutablePath());
}

//--------------------------------------------------------------------------------------------------
// The server inside the application

namespace {

struct Client {
    std::string token;
    std::string destination;
    bool interactive = true;
    AskpassHandler responder;
    std::mutex lock;
    std::map<std::pair<pid_t, std::string>, int> attempts;          // by the asking process and the question
    std::map<std::pair<pid_t, std::string>, std::string> answered; // the last answer sent, by the same
    std::atomic_int active = 0;                                     // questions being answered right now
    std::atomic_bool registered = true; // false once the ssh process is gone or doesn't need answers any longer
    std::atomic<pid_t> ssh_pid = 0;     // the ssh process the client was set up for, 0 until it's started

    Client() = default;
    Client(const Client &) = delete;
    Client &operator=(const Client &) = delete;
    ~Client()
    {
        for( auto &answer : answered )
            Wipe(answer.second);
    }
};

// True when the other end of a connected socket has closed it, e.g. the helper was terminated.
bool PeerHasGone(int _fd) noexcept
{
    pollfd pfd{.fd = _fd, .events = POLLIN, .revents = 0};
    if( poll(&pfd, 1, 0) <= 0 )
        return false;
    if( pfd.revents & (POLLHUP | POLLERR | POLLNVAL) )
        return true;
    char c = 0;
    return recv(_fd, &c, 1, MSG_PEEK | MSG_DONTWAIT) == 0;
}

// The parent of the process at the other end of a Unix socket, i.e. the ssh process that started the helper.
pid_t PeerParentPID(int _fd) noexcept
{
    pid_t peer = 0;
    socklen_t length = sizeof(peer);
    if( getsockopt(_fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) != 0 || peer <= 0 )
        return 0;
    proc_bsdinfo info{};
    if( proc_pidinfo(peer, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != static_cast<int>(sizeof(info)) )
        return 0;
    return static_cast<pid_t>(info.pbi_ppid);
}

class Server
{
public:
    static Server &Instance()
    {
        [[clang::no_destroy]] static Server server;
        return server;
    }

    std::expected<std::string, Error> SocketPath()
    {
        const auto lock = std::lock_guard{m_Lock};
        if( m_Listen < 0 )
            if( auto rc = Start(); !rc )
                return std::unexpected(rc.error());
        return m_SocketPath;
    }

    void Add(const std::shared_ptr<Client> &_client)
    {
        const auto lock = std::lock_guard{m_Lock};
        m_Clients[_client->token] = _client;
    }

    void Remove(const std::string &_token)
    {
        const auto lock = std::lock_guard{m_Lock};
        m_Clients.erase(_token);
    }

private:
    std::shared_ptr<Client> Find(std::string_view _token)
    {
        const auto lock = std::lock_guard{m_Lock};
        for( auto &[token, client] : m_Clients )
            if( ConstantTimeEqual(token, _token) )
                return client.lock();
        return nullptr;
    }

    std::expected<void, Error> Start()
    {
        // A private directory: only the current user can reach the socket.
        std::string base;
        if( const size_t len = confstr(_CS_DARWIN_USER_TEMP_DIR, nullptr, 0); len > 0 ) {
            base.resize(len);
            confstr(_CS_DARWIN_USER_TEMP_DIR, base.data(), len);
            base.resize(strlen(base.c_str()));
        }
        if( base.empty() )
            base = "/tmp/";
        if( base.back() != '/' )
            base += '/';
        std::string dir = base + "nc-askpass.XXXXXX";
        if( mkdtemp(dir.data()) == nullptr )
            return std::unexpected(Error{Error::POSIX, errno});
        chmod(dir.c_str(), S_IRWXU);
        const std::string path = dir + "/s";

        sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        if( path.size() >= sizeof(addr.sun_path) ) {
            rmdir(dir.c_str());
            return std::unexpected(Error{Error::POSIX, ENAMETOOLONG});
        }
        strlcpy(addr.sun_path, path.c_str(), sizeof(addr.sun_path));

        const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if( fd < 0 ) {
            const int err = errno;
            rmdir(dir.c_str());
            return std::unexpected(Error{Error::POSIX, err});
        }
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        if( bind(fd, reinterpret_cast<const sockaddr *>(&addr), sizeof(addr)) != 0 || listen(fd, 16) != 0 ) {
            const int err = errno;
            close(fd);
            unlink(path.c_str());
            rmdir(dir.c_str());
            return std::unexpected(Error{Error::POSIX, err});
        }
        m_Listen = fd;
        m_SocketPath = path;
        m_Directory = dir;
        [[maybe_unused]] static const bool cleanup_registered = std::atexit([] { Server::Instance().Cleanup(); }) == 0;
        std::thread([this, fd] { AcceptLoop(fd); }).detach();
        return {};
    }

    void Cleanup()
    {
        // only the file system entries, the listening thread dies with the process
        if( !m_SocketPath.empty() )
            unlink(m_SocketPath.c_str());
        if( !m_Directory.empty() )
            rmdir(m_Directory.c_str());
    }

    // The listening socket is unusable: it's dropped, and the next ssh process gets a new one.
    void Stop(int _listen)
    {
        const auto lock = std::lock_guard{m_Lock};
        if( m_Listen != _listen )
            return;
        close(m_Listen);
        Cleanup();
        m_Listen = -1;
        m_SocketPath.clear();
        m_Directory.clear();
    }

    void AcceptLoop(int _listen)
    {
        while( true ) {
            const int fd = accept(_listen, nullptr, nullptr);
            if( fd < 0 ) {
                if( errno == EINTR || errno == ECONNABORTED )
                    continue;
                if( errno == EMFILE || errno == ENFILE || errno == ENOBUFS || errno == ENOMEM ) {
                    // out of descriptors or memory for a moment: the pending helper waits in the backlog
                    std::this_thread::sleep_for(std::chrono::milliseconds{50});
                    continue;
                }
                Stop(_listen);
                return;
            }
            fcntl(fd, F_SETFD, FD_CLOEXEC);
            int one = 1;
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
            uid_t uid = 0;
            gid_t gid = 0;
            if( getpeereid(fd, &uid, &gid) != 0 || uid != geteuid() ) {
                close(fd);
                continue;
            }
            // A request may wait for the user, so each one gets its own thread.
            std::thread([this, fd] { Serve(fd); }).detach();
        }
    }

    void Serve(int _fd)
    {
        const auto close_fd = at_scope_end([_fd] { close(_fd); });
        timeval timeout{.tv_sec = 10, .tv_usec = 0}; // for reading the request only
        setsockopt(_fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

        char magic[g_Magic.size()];
        char token[g_TokenLength];
        uint8_t kind = 0;
        std::string prompt;
        if( !ReadAll(_fd, magic, sizeof(magic)) || std::string_view(magic, sizeof(magic)) != g_Magic ||
            !ReadAll(_fd, token, sizeof(token)) || !ReadAll(_fd, &kind, 1) || !ReadString(_fd, prompt) )
            return;

        const auto decline = [&] {
            const uint8_t status = 0;
            std::ignore = WriteAll(_fd, &status, 1) && WriteString(_fd, {});
        };

        const std::shared_ptr<Client> client = Find(std::string_view(token, sizeof(token)));
        if( !client || kind > static_cast<uint8_t>(AskpassRequest::Kind::Notice) ) {
            decline();
            return;
        }

        AskpassRequest request;
        request.kind = static_cast<AskpassRequest::Kind>(kind);
        request.prompt = std::move(prompt);
        request.destination = client->destination;
        request.interactive = client->interactive;
        // ssh can ask before its starter has recorded its process ID, e.g. for a local key's passphrase
        const auto started_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while( client->ssh_pid.load() == 0 && client->registered.load() && !PeerHasGone(_fd) &&
               std::chrono::steady_clock::now() < started_deadline )
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        // ssh processes started by the destination's one, e.g. a ProxyJump hop, inherit its askpass setup
        const pid_t ssh_pid = client->ssh_pid.load();
        const pid_t asking_pid = PeerParentPID(_fd);
        request.from_destination = ssh_pid > 0 && asking_pid == ssh_pid;
        request.abandoned = [&client, _fd] { return !client->registered.load() || PeerHasGone(_fd); };
        {
            const auto lock = std::lock_guard{client->lock};
            request.attempt = ++client->attempts[{asking_pid, request.prompt}];
            if( request.attempt > 1 )
                if( const auto it = client->answered.find({asking_pid, request.prompt}); it != client->answered.end() )
                    request.rejected = it->second;
        }
        const auto wipe_rejected = at_scope_end([&] { Wipe(request.rejected); });

        std::optional<std::string> answer;
        if( client->responder && client->registered ) {
            ++client->active;
            const auto inactive = at_scope_end([&] { --client->active; });
            answer = client->responder(request);
        }

        // an answer that arrives after its ssh process has gone is dropped
        if( !answer || request.kind == AskpassRequest::Kind::Notice || !client->registered ) {
            if( answer )
                Wipe(*answer);
            decline();
            return;
        }
        if( request.kind == AskpassRequest::Kind::Secret ) {
            const auto lock = std::lock_guard{client->lock};
            std::string &last = client->answered[{asking_pid, request.prompt}];
            Wipe(last);
            last = *answer;
        }
        const uint8_t status = 1;
        std::ignore = WriteAll(_fd, &status, 1) && WriteString(_fd, *answer);
        Wipe(*answer);
    }

    std::mutex m_Lock;
    int m_Listen = -1;
    std::string m_SocketPath;
    std::string m_Directory;
    std::unordered_map<std::string, std::weak_ptr<Client>> m_Clients;
};

struct Registration {
    std::shared_ptr<Client> client;
    Registration(const Registration &) = delete;
    Registration &operator=(const Registration &) = delete;
    explicit Registration(std::shared_ptr<Client> _client) : client(std::move(_client)) {}
    ~Registration()
    {
        client->registered = false; // questions still waiting for the user are abandoned
        Server::Instance().Remove(client->token);
    }
};

std::string RandomToken()
{
    uint8_t bytes[g_TokenLength / 2];
    arc4random_buf(bytes, sizeof(bytes));
    std::string token;
    for( const uint8_t b : bytes )
        token += fmt::format("{:02x}", b);
    return token;
}

} // namespace

std::expected<AskpassSetup, Error>
PrepareAskpass(AskpassHandler _responder, std::string _destination, bool _interactive)
{
    const std::string helper = AskpassHelperPath();
    if( helper.empty() ) {
        // nobody to answer: ssh must fail instead of waiting
        AskpassSetup setup;
        setup.environment = {"SSH_ASKPASS_REQUIRE=never"};
        return setup;
    }
    const std::expected<std::string, Error> socket_path = Server::Instance().SocketPath();
    if( !socket_path )
        return std::unexpected(socket_path.error());

    auto client = std::make_shared<Client>();
    client->token = RandomToken();
    client->destination = std::move(_destination);
    client->interactive = _interactive;
    client->responder = std::move(_responder);
    Server::Instance().Add(client);

    AskpassSetup setup;
    setup.environment = {"SSH_ASKPASS=" + helper,
                         "SSH_ASKPASS_REQUIRE=force",
                         std::string(g_SocketEnv) + "=" + *socket_path,
                         std::string(g_TokenEnv) + "=" + client->token};
    setup.prompt_active = [client] { return client->active.load() > 0; };
    setup.process_started = [client](pid_t _pid) { client->ssh_pid = _pid; };
    setup.keepalive = std::make_shared<Registration>(std::move(client));
    return setup;
}

//--------------------------------------------------------------------------------------------------
// Answering

AskpassResponder::AskpassResponder(Config _config) : m_Config(std::move(_config))
{
}

bool AskpassResponder::IsRememberable(const PromptClassification &_class) noexcept
{
    return _class.category == PromptCategory::Password || _class.category == PromptCategory::KeyPassphrase;
}

bool AskpassResponder::StoredSecretAnswers(const AskpassRequest &_request,
                                           const PromptClassification &_class) const noexcept
{
    // Only the first question of a kind per process: if ssh asks again, the stored secret was wrong.
    if( m_Config.stored.empty() || _request.kind != AskpassRequest::Kind::Secret || _request.attempt != 1 )
        return false;
    // Never for questions of other ssh processes, e.g. of a ProxyJump hop, which can't be told apart by the text.
    if( !_request.from_destination )
        return false;
    const bool stored_is_passphrase = !m_Config.keypath.empty();
    if( _class.category == PromptCategory::Password ) {
        // a key passphrase must never be sent to the server
        if( stored_is_passphrase )
            return false;
        return m_Config.user.empty() || _class.login.starts_with(m_Config.user + "@");
    }
    if( _class.category == PromptCategory::KeyPassphrase )
        return stored_is_passphrase && KeyPathMatches(_class.keypath, m_Config.keypath);
    return false;
}

// The same text may be asked by the destination's ssh and by a hop's one (e.g. the same host on another port),
// so their answers are kept apart.
std::string AskpassResponder::RememberedKey(const AskpassRequest &_request)
{
    return (_request.from_destination ? "destination\n" : "other\n") + _request.prompt;
}

std::optional<std::string> AskpassResponder::Remembered(const AskpassRequest &_request)
{
    const auto lock = std::lock_guard{m_Lock};
    if( const auto it = m_Typed.find(RememberedKey(_request)); it != m_Typed.end() )
        return it->second;
    return std::nullopt;
}

std::optional<std::string> AskpassResponder::Answer(const AskpassRequest &_request)
{
    const PromptClassification cls =
        _request.kind == AskpassRequest::Kind::Secret ? ClassifyPrompt(_request.prompt) : PromptClassification{};
    const bool rememberable = _request.kind == AskpassRequest::Kind::Secret && IsRememberable(cls);

    if( rememberable && _request.attempt == 1 )
        if( auto typed = Remembered(_request) )
            return typed;
    if( rememberable && _request.attempt > 1 ) {
        // ssh asks again, so the answer it got was rejected: don't offer it to later processes either, even
        // if this question is cancelled. A newer answer typed for another process meanwhile is kept.
        const auto lock = std::lock_guard{m_Lock};
        if( const auto it = m_Typed.find(RememberedKey(_request));
            it != m_Typed.end() && !_request.rejected.empty() && it->second == _request.rejected ) {
            Wipe(it->second);
            m_Typed.erase(it);
        }
    }
    if( StoredSecretAnswers(_request, cls) )
        return m_Config.stored;

    if( !_request.interactive )
        return std::nullopt;
    const AskpassHandler ask = m_Config.ask ? m_Config.ask : InteractiveAskpassHandler();
    if( !ask )
        return std::nullopt;

    if( _request.kind == AskpassRequest::Kind::Notice ) {
        std::ignore = ask(_request); // shown until ssh ends the helper, nothing to answer
        return std::nullopt;
    }

    // One question at a time: parallel operations start several ssh processes that may ask the same.
    auto prompt_lock = std::unique_lock{m_PromptLock, std::defer_lock};
    while( !prompt_lock.try_lock_for(m_Config.poll) )
        if( _request.IsAbandoned() )
            return std::nullopt;
    if( _request.IsAbandoned() ) // e.g. cancelled while another question was shown
        return std::nullopt;
    if( rememberable && _request.attempt == 1 )
        if( auto typed = Remembered(_request) ) // answered for another process meanwhile
            return typed;

    std::optional<std::string> answer = ask(_request);
    if( answer && rememberable ) {
        const auto lock = std::lock_guard{m_Lock};
        m_Typed[RememberedKey(_request)] = *answer;
    }
    return answer;
}

//--------------------------------------------------------------------------------------------------
// The helper process

bool IsAskpassHelperInvocation() noexcept
{
    const char *socket = getenv(g_SocketEnv);
    return socket != nullptr && *socket != 0;
}

int AskpassHelperMain(int _argc, char *_argv[])
{
    signal(SIGPIPE, SIG_IGN);
    const char *socket_path = getenv(g_SocketEnv);
    const char *token = getenv(g_TokenEnv);
    if( socket_path == nullptr || token == nullptr || strlen(token) != g_TokenLength )
        return 1;
    const std::string_view prompt = _argc > 1 ? std::string_view(_argv[1]) : std::string_view{};
    if( prompt.size() > g_MaxMessage )
        return 1;

    AskpassRequest::Kind kind = AskpassRequest::Kind::Secret;
    if( const char *hint = getenv("SSH_ASKPASS_PROMPT") ) {
        if( std::string_view(hint) == "confirm" )
            kind = AskpassRequest::Kind::Confirm;
        else if( std::string_view(hint) == "none" )
            kind = AskpassRequest::Kind::Notice;
    }

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if( strlen(socket_path) >= sizeof(addr.sun_path) )
        return 1;
    strlcpy(addr.sun_path, socket_path, sizeof(addr.sun_path));
    const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if( fd < 0 )
        return 1;
    const auto close_fd = at_scope_end([fd] { close(fd); });
    if( connect(fd, reinterpret_cast<const sockaddr *>(&addr), sizeof(addr)) != 0 )
        return 1;

    const uint8_t kind_byte = static_cast<uint8_t>(kind);
    if( !WriteAll(fd, g_Magic.data(), g_Magic.size()) || !WriteAll(fd, token, g_TokenLength) ||
        !WriteAll(fd, &kind_byte, 1) || !WriteString(fd, prompt) )
        return 1;

    uint8_t status = 0;
    std::string answer;
    if( !ReadAll(fd, &status, 1) || !ReadString(fd, answer) || status != 1 )
        return 1;

    if( kind == AskpassRequest::Kind::Secret ) {
        answer += '\n';
        const bool written = WriteAll(STDOUT_FILENO, answer.data(), answer.size());
        Wipe(answer);
        return written ? 0 : 1;
    }
    return 0; // a confirmation is given by the exit status alone
}

} // namespace nc::vfs::sftp
