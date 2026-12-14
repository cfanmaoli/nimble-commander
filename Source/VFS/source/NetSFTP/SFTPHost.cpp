// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/algo.h>
#include <Utility/PathManip.h>
#include "../ListingInput.h"
#include "SFTPHost.h"
#include "File.h"
#include "Errors.h"
#include "OSDetector.h"
#include "AccountsFetcher.h"
#include "LibSSH2Session.h"
#include "OpenSSHSession.h"
#include "Askpass.h"
#include <pthread.h>
#include <Base/debug.h>
#include <sys/dirent.h>

namespace nc::vfs {

using sftp::Attributes;

struct SFTPHost::AutoConnectionReturn // classic RAII stuff to prevent connections leaking in
                                      // operations
{
    AutoConnectionReturn(std::unique_ptr<sftp::Session> &_conn, SFTPHost *_this) : m_Conn(_conn), m_This(_this)
    {
        assert(_conn != nullptr);
        assert(_this != nullptr);
    }

    ~AutoConnectionReturn() { m_This->ReturnConnection(std::move(m_Conn)); }
    std::unique_ptr<sftp::Session> &m_Conn;
    SFTPHost *m_This;
};

const char *SFTPHost::UniqueTag = "net_sftp";

class SFTPHostConfiguration
{
public:
    std::string server_url;
    std::string user;
    std::string passwd;
    std::string keypath;
    std::string verbose; // cached only. not counted in operator ==
    long port = 0;       // 0 means the default: 22 for libssh2, the ssh config for OpenSSH
    std::string home;    // optional ftp ssh servers, mandatory for sftp-only servers
    SFTPEngine engine = SFTPEngine::OpenSSH;
    bool interactive = true;
    std::vector<std::string> ssh_arguments;      // extra ssh arguments, used by the tests only
    std::vector<std::string> ignored_extensions; // used by the tests only

    [[nodiscard]] static const char *Tag() { return SFTPHost::UniqueTag; }

    [[nodiscard]] const char *Junction() const { return server_url.c_str(); }

    bool operator==(const SFTPHostConfiguration &_rhs) const
    {
        return server_url == _rhs.server_url && user == _rhs.user && passwd == _rhs.passwd && keypath == _rhs.keypath &&
               port == _rhs.port && home == _rhs.home && engine == _rhs.engine && interactive == _rhs.interactive &&
               ssh_arguments == _rhs.ssh_arguments && ignored_extensions == _rhs.ignored_extensions;
    }

    [[nodiscard]] const char *VerboseJunction() const { return verbose.c_str(); }
};

VFSConfiguration SFTPHost::Configuration() const
{
    return m_Config;
}

VFSMeta SFTPHost::Meta()
{
    VFSMeta m;
    m.Tag = UniqueTag;
    m.SpawnWithConfig = []([[maybe_unused]] const VFSHostPtr &_parent,
                           const VFSConfiguration &_config,
                           VFSCancelChecker _cancel_checker) {
        return std::make_shared<SFTPHost>(_config, _cancel_checker);
    };
    m.error_domain = sftp::ErrorDomain;
    m.error_description_provider = std::make_shared<sftp::ErrorDescriptionProvider>();
    return m;
}

SFTPHost::SFTPHost(const VFSConfiguration &_config, const VFSCancelChecker &_cancel_checker)
    : Host(_config.Get<SFTPHostConfiguration>().server_url, nullptr, UniqueTag), m_Config(_config)
{
    if( const std::expected<void, Error> rc = DoInit(_cancel_checker); !rc )
        throw ErrorException(rc.error());
}

static VFSConfiguration ComposeConfguration(const SFTPHostOptions &_options)
{
    using namespace std::string_literals;
    SFTPHostConfiguration config;
    config.server_url = _options.server;
    config.user = _options.user;
    config.passwd = _options.passwd;
    config.keypath = _options.keypath;
    config.port = _options.port;
    config.verbose =
        config.user.empty() ? "sftp://"s + config.server_url : "sftp://"s + config.user + "@" + config.server_url;
    config.home = _options.home;
    config.engine = _options.engine;
    config.interactive = _options.interactive;
    config.ssh_arguments = _options.ssh_arguments;
    config.ignored_extensions = _options.ignored_extensions;
    return {std::move(config)};
}

static SFTPHostOptions MakeOptions(const std::string &_serv_url,
                                   const std::string &_user,
                                   const std::string &_passwd,
                                   const std::string &_keypath,
                                   long _port,
                                   const std::string &_home,
                                   SFTPEngine _engine)
{
    SFTPHostOptions options;
    options.server = _serv_url;
    options.user = _user;
    options.passwd = _passwd;
    options.keypath = _keypath;
    options.port = _port;
    options.home = _home;
    options.engine = _engine;
    return options;
}

SFTPHost::SFTPHost(const std::string &_serv_url,
                   const std::string &_user,
                   const std::string &_passwd,
                   const std::string &_keypath,
                   long _port,
                   const std::string &_home,
                   SFTPEngine _engine)
    : SFTPHost(MakeOptions(_serv_url, _user, _passwd, _keypath, _port, _home, _engine))
{
}

SFTPHost::SFTPHost(const SFTPHostOptions &_options, const VFSCancelChecker &_cancel_checker)
    : Host(_options.server, nullptr, UniqueTag), m_Config(ComposeConfguration(_options))
{
    if( const std::expected<void, Error> rc = DoInit(_cancel_checker); !rc )
        throw ErrorException(rc.error());
}

std::expected<void, Error> SFTPHost::DoInit(const VFSCancelChecker &_cancel_checker)
{
    using sftp::ErrorDomain;
    using sftp::Errors;

    sftp::AskpassResponder::Config askpass;
    askpass.stored = Config().passwd;
    askpass.keypath = Config().keypath;
    askpass.user = Config().user;
    m_Askpass = std::make_shared<sftp::AskpassResponder>(std::move(askpass));

    if( !UsesOpenSSH() ) {
        const std::expected<in_addr_t, Error> address = sftp::LibSSH2Session::Resolve(Config().server_url);
        if( !address )
            return std::unexpected(address.error());
        m_HostAddr = *address;
    }

    std::expected<std::unique_ptr<sftp::Session>, Error> exp_conn = SpawnSession(_cancel_checker);
    if( !exp_conn )
        return std::unexpected(exp_conn.error());
    sftp::Session &conn = **exp_conn;
    std::optional<sftp::CancelScope> cancel_scope;
    cancel_scope.emplace(conn, _cancel_checker);

    if( !UsesOpenSSH() ) {
        m_OSType = sftp::OSDetector{conn}.Detect();
        m_OSTypeDetected = true;
    }
    // With OpenSSH every remote command is a separate ssh connection, so the OS is detected only when the
    // accounts are actually needed.

    if( !Config().home.empty() ) {
        // user specified an initial path - just use it
        m_HomeDir = Config().home;
    }
    else {
        // firstly try to simulate "pwd" by using readlink() on relative "." path using regular sftp
        const std::expected<std::string, Error> realpath = conn.RealPath(".");
        if( realpath && !realpath->empty() && realpath->front() == '/' ) {
            m_HomeDir = *realpath;
        }
        else if( !realpath && IsCancellation(realpath.error()) ) { // no "pwd" fallback after a cancellation
            return std::unexpected(realpath.error());
        }
        else {
            // otherwise - use workaround with ssh commands execution - exec "pwd" on remote server.
            // this will not work on sftp-only servers (with ssh disabled)
            const std::expected<std::string, Error> pwd = conn.Execute("pwd");
            if( !pwd )
                return std::unexpected(pwd.error());
            if( pwd->empty() )
                return std::unexpected(Error{ErrorDomain, Errors::fx_failure});
            m_HomeDir = pwd->substr(0, pwd->size() - 1);
        }
    }

    cancel_scope.reset();
    ReturnConnection(std::move(*exp_conn));

    AddFeatures(HostFeatures::SetOwnership | HostFeatures::SetPermissions | HostFeatures::SetTimes);
    if( !m_OSTypeDetected || m_OSType != sftp::OSType::Unknown )
        AddFeatures(HostFeatures::FetchUsers | HostFeatures::FetchGroups);

    return {};
}

const class SFTPHostConfiguration &SFTPHost::Config() const
{
    return m_Config.GetUnchecked<SFTPHostConfiguration>();
}

const std::string &SFTPHost::HomeDir() const
{
    return m_HomeDir;
}

std::expected<std::unique_ptr<sftp::Session>, Error> SFTPHost::SpawnSession(const VFSCancelChecker &_cancel_checker)
{
    if( UsesOpenSSH() ) {
        std::expected<std::unique_ptr<sftp::OpenSSHSession>, Error> session =
            sftp::OpenSSHSession::Connect(OpenSSHParams(), _cancel_checker);
        if( !session )
            return std::unexpected(session.error());
        return std::move(*session);
    }

    sftp::LibSSH2Session::Params params;
    params.server_url = Config().server_url;
    params.user = Config().user;
    params.passwd = Config().passwd;
    params.keypath = Config().keypath;
    params.port = Config().port;
    std::expected<std::unique_ptr<sftp::LibSSH2Session>, Error> session =
        sftp::LibSSH2Session::Connect(params, m_HostAddr);
    if( !session )
        return std::unexpected(session.error());
    return std::move(*session);
}

std::expected<std::unique_ptr<sftp::Session>, Error> SFTPHost::GetConnection(const VFSCancelChecker &_cancel_checker)
{
    {
        const auto lock = std::lock_guard{m_ConnectionsLock};
        while( !m_Connections.empty() ) {
            auto connection = std::move(m_Connections.front());
            m_Connections.erase(begin(m_Connections));

            // if front connection is fine - return it
            if( connection->Alive() ) {
                return std::move(connection);
            }
            // otherwise this connection object will be destroyed.
        }
    }

    return SpawnSession(_cancel_checker);
}

void SFTPHost::ReturnConnection(std::unique_ptr<sftp::Session> _t)
{
    if( !_t || !_t->Alive() )
        return;

    const std::lock_guard<std::mutex> lock(m_ConnectionsLock);

    m_Connections.emplace_back(std::move(_t));
}

std::expected<VFSListingPtr, Error>
SFTPHost::FetchDirectoryListing(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> exp_conn = GetConnection(_cancel_checker);
    if( !exp_conn )
        return std::unexpected(exp_conn.error());

    const AutoConnectionReturn acr(*exp_conn, this);
    sftp::Session &conn = **exp_conn;
    const sftp::CancelScope cancel_scope(conn, _cancel_checker);

    // setup of listing structure
    using nc::base::variable_container;
    ListingInput listing_source;
    listing_source.hosts[0] = shared_from_this();
    listing_source.directories[0] = EnsureTrailingSlash(std::string(_path));
    listing_source.sizes.reset(variable_container<>::type::dense);
    listing_source.uids.reset(variable_container<>::type::dense);
    listing_source.gids.reset(variable_container<>::type::dense);
    listing_source.atimes.reset(variable_container<>::type::dense);
    listing_source.mtimes.reset(variable_container<>::type::dense);
    listing_source.ctimes.reset(variable_container<>::type::dense);
    listing_source.btimes.reset(variable_container<>::type::dense);
    listing_source.symlinks.reset(variable_container<>::type::sparse);

    {
        // fetch listing using readdir
        const std::expected<sftp::Handle, Error> handle = conn.OpenDir(_path);
        if( !handle )
            return std::unexpected(handle.error());
        const auto close_sftp_handle = at_scope_end([&] { std::ignore = conn.Close(*handle); });

        const bool should_have_dot_dot = !(_flags & VFSFlags::F_NoDotDot) && listing_source.directories[0] != "/";
        if( should_have_dot_dot ) {
            // create space for dot-dot entry in advance
            listing_source.filenames.emplace_back("..");
            listing_source.unix_modes.emplace_back(S_IFDIR | S_IRWXU);
            listing_source.unix_types.emplace_back(DT_DIR);
        }

        while( true ) {
            std::expected<std::vector<sftp::DirEntry>, Error> entries = conn.ReadDir(*handle);
            if( !entries )
                return std::unexpected(entries.error());
            if( entries->empty() )
                break;

            for( const sftp::DirEntry &entry : *entries ) {
                const Attributes &attrs = entry.attrs;
                int index = 0;
                if( entry.name == "." )
                    continue;                   // do not process self entry
                else if( entry.name == ".." ) { // special case for dot-dot directory
                    if( !should_have_dot_dot )
                        continue; // skip .. for root directory or if there's an option to exclude
                                  // dot-dot entries
                }
                else { // all other cases
                    listing_source.filenames.emplace_back();
                    listing_source.unix_modes.emplace_back();
                    listing_source.unix_types.emplace_back();
                    index = int(listing_source.filenames.size() - 1);
                }

                const bool has_perm = (attrs.flags & Attributes::Permissions);
                const bool has_times = (attrs.flags & Attributes::AcModTime);
                const bool has_ids = (attrs.flags & Attributes::UidGid);
                listing_source.filenames[index] = entry.name;
                listing_source.unix_modes[index] = has_perm ? mode_t(attrs.permissions) : (S_IFREG | S_IRUSR);
                listing_source.unix_types[index] = has_perm ? IFTODT(attrs.permissions) : DT_REG;
                const auto size = S_ISDIR(attrs.permissions) ? ListingInput::unknown_size
                                                             : ((attrs.flags & Attributes::Size) ? attrs.size : 0);
                listing_source.sizes.insert(index, size);
                listing_source.uids.insert(index, has_ids ? static_cast<uid_t>(attrs.uid) : 0);
                listing_source.gids.insert(index, has_ids ? static_cast<gid_t>(attrs.gid) : 0);
                listing_source.atimes.insert(index, has_times ? attrs.atime : 0);
                listing_source.mtimes.insert(index, has_times ? attrs.mtime : 0);
                listing_source.btimes.insert(index, has_times ? attrs.mtime : 0);
                listing_source.ctimes.insert(index, has_times ? attrs.mtime : 0);
            }
        }
    }

    // check for symlinks and resolve them in pipelined batches (2 RTTs -> ~1 batch RTT)
    std::vector<int> symlink_indices;
    std::vector<std::string> symlink_paths;
    for( int index = 0, index_e = static_cast<int>(listing_source.filenames.size()); index != index_e; ++index ) {
        if( listing_source.unix_types[index] == DT_LNK ) {
            symlink_indices.push_back(index);
            symlink_paths.push_back(listing_source.directories[0] + listing_source.filenames[index]);
        }
    }
    if( !symlink_paths.empty() ) {
        const std::vector<sftp::SymlinkResolution> resolved = conn.ResolveSymlinks(symlink_paths);
        for( size_t i = 0; i < symlink_indices.size() && i < resolved.size(); ++i ) {
            const int index = symlink_indices[i];
            if( resolved[i].target )
                listing_source.symlinks.insert(index, *resolved[i].target);
            if( resolved[i].target_attrs ) {
                listing_source.unix_modes[index] = mode_t(resolved[i].target_attrs->permissions);
                listing_source.sizes.insert(index, resolved[i].target_attrs->size);
            }
        }
    }

    if( !conn.Alive() && _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    return VFSListing::Build(std::move(listing_source));
}

std::expected<VFSStat, Error>
SFTPHost::Stat(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);

    const std::expected<Attributes, Error> exp_attrs = (*conn)->Stat(_path, !(_flags & VFSFlags::F_NoFollow));
    if( !exp_attrs )
        return std::unexpected(exp_attrs.error());
    const Attributes &attrs = *exp_attrs;

    VFSStat st;

    if( attrs.flags & Attributes::Permissions ) {
        st.mode = mode_t(attrs.permissions);
        st.meaning.mode = 1;
    }

    if( attrs.flags & Attributes::UidGid ) {
        st.uid = static_cast<uid_t>(attrs.uid);
        st.gid = static_cast<gid_t>(attrs.gid);
        st.meaning.uid = 1;
        st.meaning.gid = 1;
    }

    if( attrs.flags & Attributes::AcModTime ) {
        st.atime.tv_sec = attrs.atime;
        st.mtime.tv_sec = attrs.mtime;
        st.ctime.tv_sec = attrs.mtime;
        st.btime.tv_sec = attrs.mtime;
        st.meaning.atime = 1;
        st.meaning.mtime = 1;
        st.meaning.ctime = 1;
        st.meaning.btime = 1;
    }

    if( attrs.flags & Attributes::Size ) {
        st.size = attrs.size;
        st.meaning.size = 1;
    }

    return st;
}

std::expected<void, Error>
SFTPHost::IterateDirectoryListing(std::string_view _path, const std::function<bool(const VFSDirEnt &_dirent)> &_handler)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection();
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);

    const std::expected<sftp::Handle, Error> handle = (*conn)->OpenDir(_path);
    if( !handle )
        return std::unexpected(handle.error());
    const auto close_sftp_handle = at_scope_end([&] { std::ignore = (*conn)->Close(*handle); });

    while( true ) {
        const std::expected<std::vector<sftp::DirEntry>, Error> entries = (*conn)->ReadDir(*handle);
        if( !entries || entries->empty() )
            break; /* loop until we fail */

        for( const sftp::DirEntry &entry : *entries ) {
            if( entry.name == "." || entry.name == ".." )
                continue;

            if( !(entry.attrs.flags & Attributes::Permissions) )
                return {}; // can't process without meanful mode

            VFSDirEnt e;
            e.type = static_cast<VFSDirEnt::Type>(IFTODT(entry.attrs.permissions));
            e.name = entry.name;

            if( !_handler(e) )
                return {};
        }
    }

    return {};
}

std::expected<VFSStatFS, Error> SFTPHost::StatFS(std::string_view _path, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);

    const std::expected<sftp::FSStat, Error> statfs = (*conn)->StatFS(_path);
    if( !statfs )
        return std::unexpected(statfs.error());

    VFSStatFS stat;
    stat.total_bytes = statfs->blocks * statfs->frsize;
    stat.avail_bytes = statfs->bavail * statfs->frsize;
    stat.free_bytes = statfs->ffree * statfs->frsize;
    return stat;
}

std::expected<std::shared_ptr<VFSFile>, Error> SFTPHost::CreateFile(std::string_view _path,
                                                                    const VFSCancelChecker &_cancel_checker)
{
    auto file = std::make_shared<sftp::File>(_path, SharedPtr());
    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});
    return file;
}

bool SFTPHost::IsWritable() const
{
    return true; // dummy now
}

std::expected<void, Error> SFTPHost::Unlink(std::string_view _path, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);
    return (*conn)->Unlink(_path);
}

std::expected<void, Error>
SFTPHost::Rename(std::string_view _old_path, std::string_view _new_path, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);

    // An atomic rename that replaces the target, if the server can do it.
    if( const std::expected<void, Error> replacing = (*conn)->RenameReplacing(_old_path, _new_path);
        replacing || replacing.error() != Error{sftp::ErrorDomain, sftp::Errors::fx_op_unsupported} )
        return replacing;

    const std::expected<void, Error> rename_rc = (*conn)->Rename(_old_path, _new_path);
    if( rename_rc )
        return {};

    if( rename_rc.error() == Error{sftp::ErrorDomain, sftp::Errors::fx_failure} &&
        Exists(_new_path, _cancel_checker) ) {
        // it's likely that a SSH server forbids a direct usage of overwriting semantics
        // lets try to fallback to "rm + mv" scheme
        if( const std::expected<void, Error> unlink_rc = Unlink(_new_path, _cancel_checker); !unlink_rc )
            return unlink_rc;

        return (*conn)->Rename(_old_path, _new_path);
    }

    return rename_rc;
}

std::expected<void, Error> SFTPHost::RemoveDirectory(std::string_view _path, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);
    return (*conn)->RemoveDirectory(_path);
}

std::expected<void, Error>
SFTPHost::CreateDirectory(std::string_view _path, int _mode, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);
    return (*conn)->MakeDirectory(_path, static_cast<uint32_t>(_mode));
}

const std::string &SFTPHost::ServerUrl() const noexcept
{
    return Config().server_url;
}

const std::string &SFTPHost::User() const noexcept
{
    return Config().user;
}

const std::string &SFTPHost::Keypath() const noexcept
{
    return Config().keypath;
}

long SFTPHost::Port() const noexcept
{
    return Config().port;
}

SFTPEngine SFTPHost::Engine() const noexcept
{
    return Config().engine;
}

bool SFTPHost::UsesOpenSSH() const noexcept
{
    // A sandboxed process can neither run the user's ssh setup nor read ~/.ssh, so it keeps the built-in client.
    return Config().engine == SFTPEngine::OpenSSH && !base::AmISandboxed();
}

sftp::OpenSSHSession::Params SFTPHost::OpenSSHParams() const
{
    sftp::OpenSSHSession::Params params;
    params.destination = Config().server_url;
    params.user = Config().user;
    params.port = Config().port;
    params.keypath = Config().keypath;
    params.extra_arguments = Config().ssh_arguments;
    params.ignored_extensions = Config().ignored_extensions;
    params.askpass = [responder = m_Askpass, destination = Config().server_url, allowed = Config().interactive] {
        // A prompt can't be shown while the main thread waits for the connection.
        const bool interactive = allowed && pthread_main_np() == 0;
        return sftp::PrepareAskpass(
            [responder](const sftp::AskpassRequest &_request) { return responder->Answer(_request); },
            destination,
            interactive);
    };
    return params;
}

std::expected<sftp::OSType, Error> SFTPHost::DetectedOSType(sftp::Session &_session)
{
    {
        const auto lock = std::lock_guard{m_OSTypeLock};
        if( m_OSTypeDetected )
            return m_OSType;
    }
    // Not under the lock: with OpenSSH the command is a new ssh login which may wait for a prompt on the main
    // thread, while the main thread may want the lock.
    const std::expected<sftp::OSType, Error> detected = sftp::OSDetector{_session}.TryDetect();
    if( !detected )
        return detected; // e.g. cancelled or the connection failed: tried again next time
    const auto lock = std::lock_guard{m_OSTypeLock};
    if( !m_OSTypeDetected ) {
        m_OSType = *detected;
        m_OSTypeDetected = true;
    }
    return m_OSType;
}

std::expected<std::string, Error> SFTPHost::ReadSymlink(std::string_view _symlink_path,
                                                        const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);
    return (*conn)->ReadLink(_symlink_path);
}

std::expected<void, Error> SFTPHost::CreateSymlink(std::string_view _symlink_path,
                                                   std::string_view _symlink_value,
                                                   const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);
    return (*conn)->Symlink(_symlink_path, _symlink_value);
}

std::expected<void, Error>
SFTPHost::SetPermissions(std::string_view _path, uint16_t _mode, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);

    Attributes attrs;
    attrs.flags = Attributes::Permissions;
    attrs.permissions = _mode;
    return (*conn)->SetStat(_path, attrs);
}

std::expected<void, Error>
SFTPHost::SetOwnership(std::string_view _path, unsigned _uid, unsigned _gid, const VFSCancelChecker &_cancel_checker)
{
    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);

    Attributes attrs;
    attrs.flags = Attributes::UidGid;
    attrs.uid = _uid;
    attrs.gid = _gid;
    return (*conn)->SetStat(_path, attrs);
}

std::expected<void, Error> SFTPHost::SetTimes(std::string_view _path,
                                              std::optional<time_t> _birth_time,
                                              std::optional<time_t> _mod_time,
                                              std::optional<time_t> _chg_time,
                                              std::optional<time_t> _acc_time,
                                              const VFSCancelChecker &_cancel_checker)
{
    _birth_time = std::nullopt;
    _chg_time = std::nullopt;

    if( !_birth_time && !_mod_time && !_chg_time && !_acc_time )
        return {};

    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);

    if( !_mod_time || !_acc_time ) {
        const std::expected<Attributes, Error> attrs = (*conn)->Stat(_path, false);
        if( !attrs )
            return std::unexpected(attrs.error());

        if( attrs->flags & Attributes::AcModTime ) {
            if( !_mod_time )
                _mod_time = attrs->mtime;
            if( !_acc_time )
                _acc_time = attrs->atime;
        }
        else
            return std::unexpected(nc::Error{nc::Error::POSIX, ENOTSUP});
    }

    Attributes attrs;
    attrs.flags = Attributes::AcModTime;
    attrs.atime = static_cast<uint32_t>(*_acc_time);
    attrs.mtime = static_cast<uint32_t>(*_mod_time);
    return (*conn)->SetStat(_path, attrs);
}

std::expected<std::vector<VFSUser>, Error> SFTPHost::FetchUsers(const VFSCancelChecker &_cancel_checker)
{
    // With OpenSSH every remote command is a new ssh login, so the lists are fetched once per host.
    if( UsesOpenSSH() ) {
        const auto lock = std::lock_guard{m_OSTypeLock};
        if( m_CachedUsers )
            return *m_CachedUsers;
    }

    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);

    const std::expected<sftp::OSType, Error> os_type = DetectedOSType(**conn);
    if( !os_type )
        return std::unexpected(os_type.error());
    if( *os_type == sftp::OSType::Unknown )
        return std::unexpected(Error{Error::POSIX, ENODEV});

    sftp::AccountsFetcher fetcher{**conn, *os_type};
    std::expected<std::vector<VFSUser>, Error> result = fetcher.FetchUsers();
    if( result && UsesOpenSSH() ) {
        const auto lock = std::lock_guard{m_OSTypeLock};
        m_CachedUsers = *result;
    }
    return result;
}

std::expected<std::vector<VFSGroup>, Error> SFTPHost::FetchGroups(const VFSCancelChecker &_cancel_checker)
{
    // With OpenSSH every remote command is a new ssh login, so the lists are fetched once per host.
    if( UsesOpenSSH() ) {
        const auto lock = std::lock_guard{m_OSTypeLock};
        if( m_CachedGroups )
            return *m_CachedGroups;
    }

    std::expected<std::unique_ptr<sftp::Session>, Error> conn = GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    const AutoConnectionReturn acr(*conn, this);
    const sftp::CancelScope cancel_scope(**conn, _cancel_checker);

    const std::expected<sftp::OSType, Error> os_type = DetectedOSType(**conn);
    if( !os_type )
        return std::unexpected(os_type.error());
    if( *os_type == sftp::OSType::Unknown )
        return std::unexpected(Error{Error::POSIX, ENODEV});

    sftp::AccountsFetcher fetcher{**conn, *os_type};
    std::expected<std::vector<VFSGroup>, Error> result = fetcher.FetchGroups();
    if( result && UsesOpenSSH() ) {
        const auto lock = std::lock_guard{m_OSTypeLock};
        m_CachedGroups = *result;
    }
    return result;
}

} // namespace nc::vfs
