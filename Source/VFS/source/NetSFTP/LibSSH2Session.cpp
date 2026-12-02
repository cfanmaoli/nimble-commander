// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "LibSSH2Session.h"
#include "Errors.h"
#include <libssh2.h>
#include <libssh2_sftp.h>
#include <sys/socket.h>
#include <sys/param.h>
#include <netdb.h>
#include <mutex>
#include <thread>
#include <cstring>

// libssh2 is full of macros with C-style casts, hence disabling here
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

namespace nc::vfs::sftp {

static Attributes FromLibSSH2(const LIBSSH2_SFTP_ATTRIBUTES &_attrs) noexcept
{
    Attributes a;
    a.flags = static_cast<uint32_t>(_attrs.flags);
    a.size = _attrs.filesize;
    a.uid = static_cast<uint32_t>(_attrs.uid);
    a.gid = static_cast<uint32_t>(_attrs.gid);
    a.permissions = static_cast<uint32_t>(_attrs.permissions);
    a.atime = static_cast<uint32_t>(_attrs.atime);
    a.mtime = static_cast<uint32_t>(_attrs.mtime);
    return a;
}

static LIBSSH2_SFTP_ATTRIBUTES ToLibSSH2(const Attributes &_attrs) noexcept
{
    LIBSSH2_SFTP_ATTRIBUTES a;
    memset(&a, 0, sizeof(a));
    a.flags = _attrs.flags;
    a.filesize = _attrs.size;
    a.uid = _attrs.uid;
    a.gid = _attrs.gid;
    a.permissions = _attrs.permissions;
    a.atime = _attrs.atime;
    a.mtime = _attrs.mtime;
    return a;
}

static void InitLibSSH2Once()
{
    static std::once_flag once;
    call_once(once, [] {
        const int rc = libssh2_init(0);
        assert(rc == 0);
        if( rc != 0 )
            throw std::runtime_error("libssh2_init failed");
    });
}

std::expected<in_addr_t, Error> LibSSH2Session::Resolve(const std::string &_server_url)
{
    InitLibSSH2Once();
    struct hostent const *remote_host = gethostbyname(_server_url.c_str());
    if( !remote_host )
        return std::unexpected(Error{ErrorDomain, Errors::couldnt_resolve}); // need something meaningful
    if( remote_host->h_addrtype != AF_INET )
        return std::unexpected(Error{ErrorDomain, Errors::couldnt_resolve}); // need something meaningful
    return *reinterpret_cast<in_addr_t *>(remote_host->h_addr_list[0]);
}

std::expected<std::unique_ptr<LibSSH2Session>, Error> LibSSH2Session::Connect(const Params &_params, in_addr_t _address)
{
    InitLibSSH2Once();
    std::unique_ptr<LibSSH2Session> session{new LibSSH2Session};
    if( auto rc = session->DoConnect(_params, _address); !rc )
        return std::unexpected(rc.error());
    return std::move(session);
}

LibSSH2Session::~LibSSH2Session()
{
    for( auto &handle : m_Handles )
        if( handle.second.handle )
            libssh2_sftp_close(handle.second.handle);
    m_Handles.clear();

    if( m_SFTP ) {
        libssh2_sftp_shutdown(m_SFTP);
        m_SFTP = nullptr;
    }

    if( m_SSH ) {
        libssh2_session_disconnect_ex(
            m_SSH, SSH_DISCONNECT_BY_APPLICATION, "Farewell from Nimble Commander-Fork!", "");
        libssh2_session_free(m_SSH);
        m_SSH = nullptr;
    }

    if( m_Socket >= 0 ) {
        close(m_Socket);
        m_Socket = -1;
    }
}

void LibSSH2Session::KbdCallback([[maybe_unused]] const char *name,
                                 [[maybe_unused]] int name_len,
                                 [[maybe_unused]] const char *instruction,
                                 [[maybe_unused]] int instruction_len,
                                 int num_prompts,
                                 [[maybe_unused]] const LIBSSH2_USERAUTH_KBDINT_PROMPT *prompts,
                                 LIBSSH2_USERAUTH_KBDINT_RESPONSE *responses,
                                 void **abstract)
{
    const LibSSH2Session *_this = *(LibSSH2Session **)abstract;
    if( num_prompts == 1 ) {
        responses[0].text = strdup(_this->m_Password.c_str());
        responses[0].length = (unsigned)_this->m_Password.length();
    }
}

std::expected<void, Error> LibSSH2Session::DoConnect(const Params &_params, in_addr_t _address)
{
    using namespace std::chrono_literals;
    m_Password = _params.passwd;

    int rc;

    m_Socket = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in sin;
    sin.sin_family = AF_INET;
    sin.sin_port = htons(_params.port > 0 ? _params.port : 22);
    sin.sin_addr.s_addr = _address;
    if( connect(m_Socket, (struct sockaddr *)(&sin), sizeof(struct sockaddr_in)) != 0 )
        return std::unexpected(Error{ErrorDomain, Errors::connect_failed});

    int optval = 1;
    setsockopt(m_Socket, SOL_SOCKET, SO_KEEPALIVE, &optval, sizeof(optval));
    setsockopt(m_Socket, SOL_SOCKET, SO_NOSIGPIPE, &optval, sizeof(optval));

    /** This is a horrable line of code, but for unknown reason libssh2_session_handshake()
     * sporadically returns LIBSSH2_ERROR_TIMEOUT if it starts negotiation right after connect(). */
    std::this_thread::sleep_for(1ms);

    m_SSH = libssh2_session_init_ex(nullptr, nullptr, nullptr, this);
    if( !m_SSH )
        return std::unexpected(Error{Error::POSIX, ENOSYS});

    rc = libssh2_session_handshake(m_SSH, m_Socket);
    if( rc )
        return std::unexpected(Error{ErrorDomain, rc});

    const std::string &user = _params.user;
    if( !_params.keypath.empty() ) {
        rc = libssh2_userauth_publickey_fromfile_ex(
            m_SSH, user.c_str(), (unsigned)user.length(), nullptr, _params.keypath.c_str(), _params.passwd.c_str());
        if( rc ) {
            return std::unexpected(Error{ErrorDomain, rc});
        }
    }
    else {
        char *authlist = libssh2_userauth_list(m_SSH, user.c_str(), (unsigned)user.length());
        const bool has_keyboard_interactive =
            authlist != nullptr && strstr(authlist, "keyboard-interactive") != nullptr;

        int ret = LIBSSH2_ERROR_AUTHENTICATION_FAILED;
        if( has_keyboard_interactive ) // if supported - use keyboard interactive first
            ret = libssh2_userauth_keyboard_interactive_ex(m_SSH, user.c_str(), (unsigned)user.length(), &KbdCallback);
        if( ret ) // if no luck - use just password
            ret = libssh2_userauth_password_ex(m_SSH,
                                               user.c_str(),
                                               (unsigned)user.length(),
                                               _params.passwd.c_str(),
                                               (unsigned)_params.passwd.length(),
                                               nullptr);
        if( ret )
            return std::unexpected(Error{ErrorDomain, ret});
    }

    const auto banner = libssh2_session_banner_get(m_SSH);
    m_ReversedSymlinkParameters = banner && (strstr(banner, "OpenSSH") || strstr(banner, "mod_sftp"));

    m_SFTP = libssh2_sftp_init(m_SSH);
    if( !m_SFTP )
        return std::unexpected(Error{ErrorDomain, Errors::fx_init_failure});

    return {};
}

bool LibSSH2Session::Alive() const
{
    const auto socket_ok = [&] {
        int error = 0;
        socklen_t len = sizeof(error);
        const int retval = getsockopt(m_Socket, SOL_SOCKET, SO_ERROR, &error, &len);
        return retval == 0 && error == 0;
    }();

    const auto last_errno = libssh2_session_last_errno(m_SSH);
    const auto session_ok = last_errno == LIBSSH2_ERROR_NONE || last_errno == LIBSSH2_ERROR_SFTP_PROTOCOL;
    return socket_ok && session_ok;
}

bool LibSSH2Session::ServerHasReversedSymlinkParameters() const
{
    return m_ReversedSymlinkParameters;
}

Error LibSSH2Session::LastError() const
{
    if( const int sess_errno = libssh2_session_last_errno(m_SSH); sess_errno != 0 ) {
        if( sess_errno == LIBSSH2_ERROR_SFTP_PROTOCOL )
            return Error{ErrorDomain, static_cast<int64_t>(libssh2_sftp_last_error(m_SFTP))};
        else
            return Error{ErrorDomain, static_cast<int64_t>(sess_errno)};
    }
    return Error{ErrorDomain, Errors::sftp_protocol};
}

LibSSH2Session::OpenHandle *LibSSH2Session::Find(Handle _handle)
{
    const auto it = m_Handles.find(_handle);
    return it == m_Handles.end() ? nullptr : &it->second;
}

Handle LibSSH2Session::Insert(LIBSSH2_SFTP_HANDLE *_handle)
{
    const Handle h = ++m_LastHandle;
    m_Handles.emplace(h, OpenHandle{.handle = _handle, .position = 0});
    return h;
}

std::expected<Attributes, Error> LibSSH2Session::Stat(std::string_view _path, bool _follow_symlinks)
{
    LIBSSH2_SFTP_ATTRIBUTES attrs;
    const int rc = libssh2_sftp_stat_ex(m_SFTP,
                                        _path.data(),
                                        static_cast<unsigned>(_path.length()),
                                        _follow_symlinks ? LIBSSH2_SFTP_STAT : LIBSSH2_SFTP_LSTAT,
                                        &attrs);
    if( rc )
        return std::unexpected(LastError());
    return FromLibSSH2(attrs);
}

std::expected<Handle, Error> LibSSH2Session::OpenDir(std::string_view _path)
{
    LIBSSH2_SFTP_HANDLE *const handle =
        libssh2_sftp_open_ex(m_SFTP, _path.data(), static_cast<unsigned>(_path.length()), 0, 0, LIBSSH2_SFTP_OPENDIR);
    if( !handle )
        return std::unexpected(LastError());
    return Insert(handle);
}

std::expected<std::vector<DirEntry>, Error> LibSSH2Session::ReadDir(Handle _handle)
{
    OpenHandle *const h = Find(_handle);
    if( h == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});

    // As before, a failure of readdir is treated as the end of the listing.
    std::vector<DirEntry> entries;
    constexpr size_t batch = 256;
    char filename[MAXPATHLEN];
    LIBSSH2_SFTP_ATTRIBUTES attrs;
    while( entries.size() < batch &&
           libssh2_sftp_readdir_ex(h->handle, filename, sizeof(filename), nullptr, 0, &attrs) > 0 ) {
        entries.push_back(DirEntry{.name = filename, .attrs = FromLibSSH2(attrs)});
    }
    return entries;
}

std::expected<Handle, Error> LibSSH2Session::Open(std::string_view _path, uint32_t _open_flags, uint32_t _mode)
{
    static_assert(OpenFlags::Read == LIBSSH2_FXF_READ);
    static_assert(OpenFlags::Write == LIBSSH2_FXF_WRITE);
    static_assert(OpenFlags::Append == LIBSSH2_FXF_APPEND);
    static_assert(OpenFlags::Create == LIBSSH2_FXF_CREAT);
    static_assert(OpenFlags::Truncate == LIBSSH2_FXF_TRUNC);
    static_assert(OpenFlags::Exclusive == LIBSSH2_FXF_EXCL);
    LIBSSH2_SFTP_HANDLE *const handle = libssh2_sftp_open_ex(m_SFTP,
                                                             _path.data(),
                                                             static_cast<unsigned>(_path.length()),
                                                             _open_flags,
                                                             static_cast<long>(_mode),
                                                             LIBSSH2_SFTP_OPENFILE);
    if( handle == nullptr )
        return std::unexpected(LastError());
    return Insert(handle);
}

std::expected<Attributes, Error> LibSSH2Session::FStat(Handle _handle)
{
    OpenHandle *const h = Find(_handle);
    if( h == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});
    LIBSSH2_SFTP_ATTRIBUTES attrs;
    if( libssh2_sftp_fstat_ex(h->handle, &attrs, 0) < 0 )
        return std::unexpected(LastError());
    return FromLibSSH2(attrs);
}

std::expected<size_t, Error> LibSSH2Session::Read(Handle _handle, uint64_t _offset, void *_buf, size_t _size)
{
    OpenHandle *const h = Find(_handle);
    if( h == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});

    // Seeking discards libssh2's read-ahead, so it's done only when the offset actually changes.
    if( h->position != _offset ) {
        libssh2_sftp_seek64(h->handle, _offset);
        h->position = libssh2_sftp_tell64(h->handle);
    }

    const ssize_t rc = libssh2_sftp_read(h->handle, static_cast<char *>(_buf), _size);
    if( rc < 0 )
        return std::unexpected(LastError());
    h->position += rc;
    return static_cast<size_t>(rc);
}

std::expected<size_t, Error> LibSSH2Session::Write(Handle _handle, uint64_t _offset, const void *_buf, size_t _size)
{
    OpenHandle *const h = Find(_handle);
    if( h == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});

    if( h->position != _offset ) {
        libssh2_sftp_seek64(h->handle, _offset);
        h->position = libssh2_sftp_tell64(h->handle);
    }

    const ssize_t rc = libssh2_sftp_write(h->handle, static_cast<const char *>(_buf), _size);
    if( rc < 0 )
        return std::unexpected(LastError());
    h->position += rc;
    return static_cast<size_t>(rc);
}

std::expected<void, Error> LibSSH2Session::Close(Handle _handle)
{
    const auto it = m_Handles.find(_handle);
    if( it == m_Handles.end() )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});
    const int rc = libssh2_sftp_close_handle(it->second.handle);
    m_Handles.erase(it);
    if( rc < 0 )
        return std::unexpected(LastError());
    return {};
}

std::expected<void, Error> LibSSH2Session::Unlink(std::string_view _path)
{
    if( libssh2_sftp_unlink_ex(m_SFTP, _path.data(), static_cast<unsigned>(_path.length())) < 0 )
        return std::unexpected(LastError());
    return {};
}

std::expected<void, Error> LibSSH2Session::Rename(std::string_view _old_path, std::string_view _new_path)
{
    const auto rename_flags = LIBSSH2_SFTP_RENAME_OVERWRITE | LIBSSH2_SFTP_RENAME_ATOMIC | LIBSSH2_SFTP_RENAME_NATIVE;
    const auto rc = libssh2_sftp_rename_ex(m_SFTP,
                                           _old_path.data(),
                                           static_cast<unsigned>(_old_path.length()),
                                           _new_path.data(),
                                           static_cast<unsigned>(_new_path.length()),
                                           rename_flags);
    if( rc == LIBSSH2_ERROR_NONE )
        return {};
    return std::unexpected(LastError());
}

std::expected<void, Error> LibSSH2Session::MakeDirectory(std::string_view _path, uint32_t _mode)
{
    if( libssh2_sftp_mkdir_ex(m_SFTP, _path.data(), static_cast<unsigned>(_path.length()), _mode) < 0 )
        return std::unexpected(LastError());
    return {};
}

std::expected<void, Error> LibSSH2Session::RemoveDirectory(std::string_view _path)
{
    if( libssh2_sftp_rmdir_ex(m_SFTP, _path.data(), static_cast<unsigned>(_path.length())) < 0 )
        return std::unexpected(LastError());
    return {};
}

std::expected<std::string, Error> LibSSH2Session::ReadLink(std::string_view _path)
{
    char buffer[MAXPATHLEN];
    const int rc = libssh2_sftp_symlink_ex(
        m_SFTP, _path.data(), static_cast<unsigned>(_path.length()), buffer, sizeof(buffer) - 1, LIBSSH2_SFTP_READLINK);
    if( rc < 0 )
        return std::unexpected(LastError());
    return std::string(buffer, rc);
}

std::expected<void, Error> LibSSH2Session::Symlink(std::string_view _link_path, std::string_view _link_value)
{
    const auto rc = m_ReversedSymlinkParameters ? libssh2_sftp_symlink_ex(m_SFTP,
                                                                          _link_value.data(),
                                                                          static_cast<unsigned>(_link_value.length()),
                                                                          (char *)_link_path.data(),
                                                                          static_cast<unsigned>(_link_path.length()),
                                                                          LIBSSH2_SFTP_SYMLINK)
                                                : libssh2_sftp_symlink_ex(m_SFTP,
                                                                          _link_path.data(),
                                                                          static_cast<unsigned>(_link_path.length()),
                                                                          (char *)_link_value.data(),
                                                                          static_cast<unsigned>(_link_value.length()),
                                                                          LIBSSH2_SFTP_SYMLINK);
    if( rc == 0 )
        return {};
    return std::unexpected(LastError());
}

std::expected<void, Error> LibSSH2Session::SetStat(std::string_view _path, const Attributes &_attrs)
{
    LIBSSH2_SFTP_ATTRIBUTES attrs = ToLibSSH2(_attrs);
    const auto rc =
        libssh2_sftp_stat_ex(m_SFTP, _path.data(), static_cast<unsigned>(_path.length()), LIBSSH2_SFTP_SETSTAT, &attrs);
    if( rc == 0 )
        return {};
    return std::unexpected(LastError());
}

std::expected<std::string, Error> LibSSH2Session::RealPath(std::string_view _path)
{
    char buffer[MAXPATHLEN];
    const int rc = libssh2_sftp_symlink_ex(
        m_SFTP, _path.data(), static_cast<unsigned>(_path.length()), buffer, sizeof(buffer) - 1, LIBSSH2_SFTP_REALPATH);
    if( rc < 0 )
        return std::unexpected(LastError());
    return std::string(buffer, rc);
}

std::expected<FSStat, Error> LibSSH2Session::StatFS(std::string_view _path)
{
    LIBSSH2_SFTP_STATVFS statfs;
    if( libssh2_sftp_statvfs(m_SFTP, _path.data(), _path.length(), &statfs) < 0 )
        return std::unexpected(LastError());
    FSStat st;
    st.bsize = statfs.f_bsize;
    st.frsize = statfs.f_frsize;
    st.blocks = statfs.f_blocks;
    st.bfree = statfs.f_bfree;
    st.bavail = statfs.f_bavail;
    st.files = statfs.f_files;
    st.ffree = statfs.f_ffree;
    st.favail = statfs.f_favail;
    st.fsid = statfs.f_fsid;
    st.flag = statfs.f_flag;
    st.namemax = statfs.f_namemax;
    return st;
}

std::expected<std::string, Error> LibSSH2Session::Execute(const std::string &_command)
{
    LIBSSH2_CHANNEL *channel = libssh2_channel_open_session(m_SSH);
    if( channel == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::channel_failure});

    int rc = libssh2_channel_exec(channel, _command.c_str());
    if( rc < 0 ) {
        libssh2_channel_close(channel);
        libssh2_channel_free(channel);
        return std::unexpected(Error{ErrorDomain, rc});
    }

    std::string response;
    char buffer[4096];
    while( (rc = (int)libssh2_channel_read(channel, buffer, sizeof(buffer))) > 0 )
        response.append(buffer, rc);

    libssh2_channel_close(channel);
    libssh2_channel_free(channel);

    if( rc < 0 )
        return std::unexpected(Error{ErrorDomain, rc});

    return response;
}

} // namespace nc::vfs::sftp

#pragma clang diagnostic pop
