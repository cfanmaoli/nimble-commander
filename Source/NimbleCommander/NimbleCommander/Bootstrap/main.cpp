// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "CLI.h"
#include <Base/SysLocale.h>
#include <VFS/NetSFTP.h>

extern "C" int NSApplicationMain(int argc, const char *argv[]);

int main(int argc, char *argv[])
{
    // The SFTP OpenSSH engine starts this executable as SSH_ASKPASS - answer ssh and quit without any UI.
    if( nc::vfs::sftp::IsAskpassHelperInvocation() )
        return nc::vfs::sftp::AskpassHelperMain(argc, argv);
    nc::vfs::sftp::UseThisExecutableAsAskpassHelper();

    nc::bootstrap::ProcessCLIUsage(argc, argv);
    nc::base::SetSystemLocaleAsCLocale();
    return NSApplicationMain(argc, const_cast<const char **>(argv));
}
