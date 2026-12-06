// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "VFSInit.h"
#include <VFS/Native.h>
#include <VFS/ArcLA.h>
#include <VFS/ArcLARaw.h>
#include <VFS/PS.h>
#include <VFS/XAttr.h>
#include <VFS/NetFTP.h>
#include <VFS/NetSFTP.h>
#include <VFS/NetWebDAV.h>
#include <VFS/RarHelper.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/Core/SFTPAskpassPrompt.h>

namespace nc::bootstrap {

void RegisterAvailableVFS()
{
    static constexpr std::string_view kAllowArchiveEditing = "filePanel.general.allowArchiveEditing";
    const auto apply_archive_editing = [] {
        const bool enabled = !GlobalConfig().Has(kAllowArchiveEditing) || GlobalConfig().GetBool(kAllowArchiveEditing);
        vfs::ArchiveHost::SetEditingEnabled(enabled);
    };
    apply_archive_editing();
    [[clang::no_destroy]] static const auto archive_editing_ticket =
        GlobalConfig().Observe(kAllowArchiveEditing, apply_archive_editing);

    auto native_meta = VFSNativeHost::Meta();
    native_meta.SpawnWithConfig = [](const VFSHostPtr &, const VFSConfiguration &, VFSCancelChecker) {
        return NCAppDelegate.me.nativeHostPtr;
    };

    VFSFactory::Instance().RegisterVFS(std::move(native_meta));
    VFSFactory::Instance().RegisterVFS(vfs::PSHost::Meta());
    VFSFactory::Instance().RegisterVFS(vfs::SFTPHost::Meta());
    core::InstallSFTPAskpassPrompt();
    VFSFactory::Instance().RegisterVFS(vfs::FTPHost::Meta());
    VFSFactory::Instance().RegisterVFS(vfs::ArchiveHost::Meta());
    VFSFactory::Instance().RegisterVFS(vfs::ArchiveRawHost::Meta());
    VFSFactory::Instance().RegisterVFS(vfs::XAttrHost::Meta());
    VFSFactory::Instance().RegisterVFS(vfs::WebDAVHost::Meta());
    // The RAR VFS is registered even while the optional component is disabled: the metadata is
    // static, hosts are only created on demand.
    VFSFactory::Instance().RegisterVFS(vfs::rar::RarHelperHostMeta());
}

} // namespace nc::bootstrap
