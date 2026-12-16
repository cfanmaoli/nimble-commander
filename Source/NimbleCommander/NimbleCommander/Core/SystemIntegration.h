// Copyright (C) 2026 Michael Kazakov, The Das Commander contributors, and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <functional>

namespace nc::core {

// Manages macOS System Integration for NC Fork:
// 1) Default folder handler (public.folder via com.apple.LaunchServices/com.apple.launchservices.secure LSHandlers).
//    Modern macOS rejects public.folder in NSWorkspace.setDefaultApplicationAtURL and
//    LSSetDefaultRoleHandlerForContentType with OSStatus -50 (paramErr), so writing LSHandlers directly
//    (the same mechanism used by ForkLift / Path Finder) is the supported non-sandboxed approach.
//    It also allows an exact undo, which those APIs cannot do: they have no way to unset a handler.
// 2) Global NSFileViewer preference for "Reveal / Show in Finder" requests from other apps, paired with an
//    app-domain NSFileViewer = com.apple.finder override so NC Fork's own "Reveal in Finder" still opens Finder.
//
// Enabling records the earlier state ahead of writing and attempts rollback on write failure; disabling restores
// the exact earlier state (or removes the setting when nothing was set) and leaves another app's setting alone
// if it has taken over in the meantime.
class SystemIntegration
{
public:
    // The LSHandlers array, or nil when the key is missing. The writer removes the key for nil and stores any array,
    // including an empty one, as it is.
    using HandlersReader = std::function<NSArray<NSDictionary<NSString *, id> *> *()>;
    using HandlersWriter = std::function<bool(NSArray<NSDictionary<NSString *, id> *> *)>;
    using FileViewerReader = std::function<NSString *()>;
    using FileViewerWriter = std::function<bool(NSString *)>;

    // The public.folder LSHandlers entries found before enabling, stored verbatim. An empty array means that
    // there were none, a missing key that nothing was recorded.
    static constexpr const char *g_FolderHandlerSnapshotKey = "nc.integration.folderHandler.snapshot";
    // The complete LSHandlers state found before enabling, and the array written instead. While LSHandlers still
    // equals the written array, turning off writes the original back as it was; otherwise the snapshot entries
    // replace ours. The original is a dictionary holding the array under "handlers", without it when the key was
    // missing, so that a missing key and an empty array stay distinct.
    static constexpr const char *g_FolderHandlerOriginalKey = "nc.integration.folderHandler.original";
    static constexpr const char *g_FolderHandlerWrittenKey = "nc.integration.folderHandler.written";
    // What enabling NSFileViewer replaced: a dictionary with the global value under "global" and the value in
    // NC Fork's own domain under "own", each missing when it was not set. A missing key: nothing recorded.
    static constexpr const char *g_FileViewerRecordKey = "nc.integration.fileViewer.record";
    // Legacy keys written by NC Fork 2.1.0, consulted as a best-effort fallback when disabling a pre-existing switch.
    static constexpr const char *g_LegacyPreviousFolderHandlerKey = "nc.integration.folderHandler.previous";
    static constexpr const char *g_LegacyPreviousFileViewerKey = "nc.integration.fileViewer.previous";
    // NSFileViewer in NC Fork's own defaults domain, which takes precedence over NSGlobalDomain in this
    // process, so that its own "Reveal in Finder" commands keep going to Finder.
    static constexpr const char *g_FileViewerKey = "NSFileViewer";
    static constexpr const char *g_FinderBundleID = "com.apple.finder";

    // --- Default folder handler (public.folder) ---
    [[nodiscard]] static NSString *CurrentFolderHandlerBundleID();
    [[nodiscard]] static bool IsDefaultFolderHandler(NSString *_self_bundle_id = NSBundle.mainBundle.bundleIdentifier);

    // The bundle ID of the public.folder handler in an LSHandlers array, or nil.
    [[nodiscard]] static NSString *FolderHandlerInHandlers(NSArray<NSDictionary<NSString *, id> *> *_handlers);

    [[nodiscard]] static NSArray<NSDictionary<NSString *, id> *> *
    StoredFolderHandlerSnapshot(NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);

    static void RegisterCurrentBundleWithLaunchServices();
    [[nodiscard]] static bool SetDefaultFolderHandler(bool _enable);

    // Testable overload for LSHandlers array manipulation without touching user LaunchServices plist.
    [[nodiscard]] static bool SetDefaultFolderHandler(bool _enable,
                                                      NSString *_self_bundle_id,
                                                      NSUserDefaults *_defaults,
                                                      const HandlersReader &_read_handlers,
                                                      const HandlersWriter &_write_handlers);

    // --- Global NSFileViewer ("Reveal in Finder") ---
    [[nodiscard]] static NSString *CurrentFileViewerBundleID();
    [[nodiscard]] static bool IsDefaultFileViewer(NSString *_self_bundle_id = NSBundle.mainBundle.bundleIdentifier);

    [[nodiscard]] static NSString *
    StoredPreviousFileViewer(NSUserDefaults *_defaults = NSUserDefaults.standardUserDefaults);

    [[nodiscard]] static bool SetDefaultFileViewer(bool _enable);

    // Testable overload for NSFileViewer state transitions without touching NSGlobalDomain. _defaults_domain names
    // the persistent domain of _defaults (the bundle ID, or a test suite), read to record its own NSFileViewer value.
    [[nodiscard]] static bool SetDefaultFileViewer(bool _enable,
                                                   NSString *_self_bundle_id,
                                                   NSUserDefaults *_defaults,
                                                   NSString *_defaults_domain,
                                                   const FileViewerReader &_read_global,
                                                   const FileViewerWriter &_write_global);
};

} // namespace nc::core
