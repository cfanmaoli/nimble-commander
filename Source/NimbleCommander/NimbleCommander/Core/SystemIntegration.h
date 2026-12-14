// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <functional>

namespace nc::core {

// Manages macOS System Integration for Nimble Commander-Fork:
// 1) Default folder handler (public.folder via com.apple.LaunchServices/com.apple.launchservices.secure LSHandlers).
//    Modern macOS rejects public.folder in NSWorkspace.setDefaultApplicationAtURL and
//    LSSetDefaultRoleHandlerForContentType with OSStatus -50 (paramErr), so writing LSHandlers directly
//    (the same mechanism used by ForkLift / Path Finder) is the supported non-sandboxed approach.
// 2) Global NSFileViewer preference for "Reveal / Show in Finder" requests from other apps.
class SystemIntegration
{
public:
    static constexpr const char *g_PreviousFolderHandlerKey = "nc.integration.folderHandler.previous";
    static constexpr const char *g_PreviousFileViewerKey = "nc.integration.fileViewer.previous";
    static constexpr const char *g_FinderBundleID = "com.apple.finder";

    // --- Default folder handler (public.folder) ---
    [[nodiscard]] static NSString *CurrentFolderHandlerBundleID();
    [[nodiscard]] static bool IsDefaultFolderHandler(NSString *_self_bundle_id = NSBundle.mainBundle.bundleIdentifier);

    [[nodiscard]] static NSString *
    StoredPreviousFolderHandler(NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);
    [[nodiscard]] static NSString *
    RestoreTargetFolderHandler(NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);
    static void RememberPreviousFolderHandler(NSString *_bundle_id,
                                              NSString *_self_bundle_id = NSBundle.mainBundle.bundleIdentifier,
                                              NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);
    static void ForgetPreviousFolderHandler(NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);

    static void RegisterCurrentBundleWithLaunchServices();
    [[nodiscard]] static bool SetDefaultFolderHandler(bool _enable);

    // Testable overload for LSHandlers array manipulation without touching user LaunchServices plist.
    static bool
    SetDefaultFolderHandler(bool _enable,
                            NSString *_self_bundle_id,
                            NSUserDefaults *_defaults,
                            const std::function<NSArray<NSDictionary<NSString *, id> *> *()> &_read_handlers,
                            const std::function<bool(NSArray<NSDictionary<NSString *, id> *> *)> &_write_handlers);

    // --- Global NSFileViewer ("Reveal in Finder") ---
    [[nodiscard]] static NSString *CurrentFileViewerBundleID();
    [[nodiscard]] static bool IsDefaultFileViewer(NSString *_self_bundle_id = NSBundle.mainBundle.bundleIdentifier);

    [[nodiscard]] static NSString *
    StoredPreviousFileViewer(NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);
    static void RememberPreviousFileViewer(NSString *_bundle_id,
                                           NSString *_self_bundle_id = NSBundle.mainBundle.bundleIdentifier,
                                           NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);
    static void ForgetPreviousFileViewer(NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);

    [[nodiscard]] static bool SetDefaultFileViewer(bool _enable);

    // Testable overload for NSFileViewer state transitions without touching NSGlobalDomain.
    static bool SetDefaultFileViewer(bool _enable,
                                     NSString *_self_bundle_id,
                                     NSUserDefaults *_defaults,
                                     const std::function<NSString *()> &_read_global,
                                     const std::function<bool(NSString *)> &_write_global);
};

} // namespace nc::core
