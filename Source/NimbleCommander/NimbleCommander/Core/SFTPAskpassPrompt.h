// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

namespace nc::core {

// Lets the SFTP OpenSSH engine ask the user for passwords, passphrases, one-time codes and host key
// confirmations that ssh needs and the connection doesn't have.
void InstallSFTPAskpassPrompt();

} // namespace nc::core
