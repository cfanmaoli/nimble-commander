// Copyright (C) 2015-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "NetworkConnectionsManager.h"
#include <Base/debug.h>

namespace nc::panel {

using namespace std::literals;

nc::base::UUID NetworkConnectionsManager::MakeUUID()
{
    return nc::base::UUID::Generate();
}

static const std::string &PrefixForShareProtocol(NetworkConnectionsManager::LANShare::Protocol p)
{
    [[clang::no_destroy]] static const auto smb = "smb"s;
    [[clang::no_destroy]] static const auto afp = "afp"s;
    [[clang::no_destroy]] static const auto nfs = "nfs"s;
    [[clang::no_destroy]] static const auto unknown = ""s;
    if( p == NetworkConnectionsManager::LANShare::Protocol::SMB )
        return smb;
    if( p == NetworkConnectionsManager::LANShare::Protocol::AFP )
        return afp;
    if( p == NetworkConnectionsManager::LANShare::Protocol::NFS )
        return nfs;
    return unknown;
}

struct ConnectionPathBuilder : public NetworkConnectionsManager::ConnectionVisitor {
    ConnectionPathBuilder(const NetworkConnectionsManager::Connection &_connection) : connection(_connection)
    {
        connection.Accept(*this);
    }
    std::string Path() { return std::move(path); }

private:
    void Visit(const NetworkConnectionsManager::FTP &ftp) override
    {
        path = "ftp://" + (ftp.user.empty() ? ftp.host : ftp.user + "@" + ftp.host);
    }
    void Visit(const NetworkConnectionsManager::SFTP &sftp) override
    {
        path = "sftp://" + (sftp.user.empty() ? sftp.host : sftp.user + "@" + sftp.host);
    }
    void Visit(const NetworkConnectionsManager::LANShare &share) override
    {
        path =
            PrefixForShareProtocol(share.proto) + "://" +
            (share.user.empty() ? share.host + "/" + share.share : share.user + "@" + share.host + "/" + share.share);
    }
    void Visit(const NetworkConnectionsManager::WebDAV &webdav) override
    {
        path = (webdav.https ? "https://" : "http://") + (webdav.user.empty() ? "" : webdav.user + "@") + webdav.host +
               (webdav.path.empty() ? "" : "/" + webdav.path);
    }

    std::string path;
    const NetworkConnectionsManager::Connection &connection;
};

std::string NetworkConnectionsManager::MakeConnectionPath(const Connection &_connection)
{
    return ConnectionPathBuilder{_connection}.Path();
}

std::string NetworkConnectionsManager::TitleForConnection(const Connection &_conn)
{
    return _conn.Title().empty() ? MakeConnectionPath(_conn) : _conn.Title() + " - " + MakeConnectionPath(_conn);
}

NetworkConnectionsManager::Connection::Connection() : m_Object{nullptr}
{
    throw std::domain_error("invalid connection construction");
}

const std::string &NetworkConnectionsManager::Connection::Title() const noexcept
{
    return m_Object->Title();
}

const nc::base::UUID &NetworkConnectionsManager::Connection::Uuid() const noexcept
{
    return m_Object->Uuid();
}

bool NetworkConnectionsManager::Connection::operator==(const Connection &_rhs) const noexcept
{
    return m_Object == _rhs.m_Object || m_Object->Equal(*_rhs.m_Object);
}

bool NetworkConnectionsManager::Connection::operator!=(const Connection &_rhs) const noexcept
{
    return !(*this == _rhs);
}

void NetworkConnectionsManager::Connection::Accept(NetworkConnectionsManager::ConnectionVisitor &_visitor) const
{
    m_Object->Accept(_visitor);
}

NetworkConnectionsManager::ConnectionVisitor::~ConnectionVisitor() = default;

void NetworkConnectionsManager::ConnectionVisitor::Visit(const NetworkConnectionsManager::FTP & /*unused*/)
{
}

void NetworkConnectionsManager::ConnectionVisitor::Visit(const NetworkConnectionsManager::SFTP & /*unused*/)
{
}

void NetworkConnectionsManager::ConnectionVisitor::Visit(const NetworkConnectionsManager::LANShare & /*unused*/)
{
}

void NetworkConnectionsManager::ConnectionVisitor::Visit(const NetworkConnectionsManager::WebDAV & /*unused*/)
{
}

bool NetworkConnectionsManager::FTP::operator==(const FTP &_rhs) const noexcept
{
    return BaseConnection::operator==(_rhs) && user == _rhs.user && host == _rhs.host && path == _rhs.path &&
           port == _rhs.port && active == _rhs.active;
}

bool NetworkConnectionsManager::UsesBuiltinSSH(const SFTP &_conn, bool _sandboxed) noexcept
{
    return _conn.builtin_ssh || _sandboxed;
}

bool NetworkConnectionsManager::UsesBuiltinSSH(const SFTP &_conn) noexcept
{
    return UsesBuiltinSSH(_conn, nc::base::AmISandboxed());
}

bool NetworkConnectionsManager::NeedsPasswordBeforeConnecting(const Connection &_conn, bool _sandboxed)
{
    if( const auto sftp = _conn.Cast<SFTP>() )
        return UsesBuiltinSSH(*sftp, _sandboxed);
    return true;
}

bool NetworkConnectionsManager::NeedsPasswordBeforeConnecting(const Connection &_conn)
{
    return NeedsPasswordBeforeConnecting(_conn, nc::base::AmISandboxed());
}

bool NetworkConnectionsManager::ShouldSavePassword(const Connection &_conn, const std::string &_password)
{
    return !_password.empty() || NeedsPasswordBeforeConnecting(_conn);
}

bool NetworkConnectionsManager::ShouldUpdateEditedPassword(const Connection &_previous,
                                                           const std::string &_previous_password,
                                                           const Connection &_edited,
                                                           const std::string &_edited_password)
{
    if( !ShouldSavePassword(_edited, _edited_password) ) {
        // Clearing an OpenSSH password only affects the same Keychain target. Another target may
        // already have credentials of its own.
        const auto previous = _previous.Cast<SFTP>();
        const auto edited = _edited.Cast<SFTP>();
        return !_previous_password.empty() && previous && edited && previous->host == edited->host &&
               previous->user == edited->user;
    }
    return _edited_password != _previous_password || _edited != _previous;
}

bool NetworkConnectionsManager::SFTP::operator==(const SFTP &_rhs) const noexcept
{
    return BaseConnection::operator==(_rhs) && user == _rhs.user && host == _rhs.host && keypath == _rhs.keypath &&
           port == _rhs.port && builtin_ssh == _rhs.builtin_ssh;
}

bool NetworkConnectionsManager::LANShare::operator==(const LANShare &_rhs) const noexcept
{
    return BaseConnection::operator==(_rhs) && host == _rhs.host && user == _rhs.user && share == _rhs.share &&
           mountpoint == _rhs.mountpoint && proto == _rhs.proto;
}

bool NetworkConnectionsManager::WebDAV::operator==(const WebDAV &_rhs) const noexcept
{
    return BaseConnection::operator==(_rhs) && host == _rhs.host && path == _rhs.path && user == _rhs.user &&
           port == _rhs.port && https == _rhs.https;
}

} // namespace nc::panel
