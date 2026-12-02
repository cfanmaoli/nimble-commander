// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Panel/NetworkConnectionsManager.h>
#include <VFS/NetSFTP.h>

namespace nc::core {

// Translates a saved SFTP connection into the options of an SFTP host.
inline vfs::SFTPHostOptions SFTPHostOptionsForConnection(const panel::NetworkConnectionsManager::SFTP &_connection,
                                                         const std::string &_password,
                                                         bool _allow_prompts = true)
{
    vfs::SFTPHostOptions options;
    options.server = _connection.host;
    options.user = _connection.user;
    options.passwd = _password;
    options.keypath = _connection.keypath;
    options.port = _connection.port;
    // a sandboxed process falls back to the built-in client in SFTPHost itself
    options.engine = _connection.builtin_ssh ? vfs::SFTPEngine::LibSSH2 : vfs::SFTPEngine::OpenSSH;
    options.interactive = _allow_prompts;
    return options;
}

} // namespace nc::core
