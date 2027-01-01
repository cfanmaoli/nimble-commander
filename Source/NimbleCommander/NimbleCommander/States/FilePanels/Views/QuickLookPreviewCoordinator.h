// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <VFS/VFS_fwd.h>
#include <Cocoa/Cocoa.h>
#include <cstdint>
#include <filesystem>
#include <string>
#include <string_view>

namespace nc::panel {
class QuickLookVFSBridge;
}

enum class NCQuickLookPreviewOutcome : uint8_t {
    ReadyNativeURL,
    ReadyVFSURL,
    DatalessCloudFile,
    Unavailable,
};

enum class NCQuickLookMountRelease : uint8_t {
    None,
    DisplayedOnly,
    All,
};

/**
 * Coordinates QuickLook preview lifecycle, VFS extraction serialization, debouncing,
 * SF_DATALESS cloud-only detection, volume-unmount cleanup, LRU path pinning, and
 * hazardous-extension workaround tracking across QuickLookOverlay, QuickLookPanel,
 * and PanelGalleryCentralView.
 */
@interface NCQuickLookPreviewCoordinator : NSObject

+ (dispatch_queue_t _Nonnull)sharedVFSSerialQueue;

- (instancetype _Nullable)initWithBridge:(nc::panel::QuickLookVFSBridge &)_bridge
                 hazardousExtensionsList:(const std::string &)_hazard_list;

@property(nonatomic, copy, nullable) void (^onUnmountClear)(NCQuickLookMountRelease release);
@property(nonatomic, readonly) bool isClosed;
@property(nonatomic, readonly) bool currentPreviewIsHazardous;
@property(nonatomic, readonly) uint64_t currentTicket;

- (bool)isHazardousPath:(std::string_view)_path;
- (bool)consumeHazardousResetNeeded;
- (void)markPreviewCommittedAtPath:(std::string_view)_path;
- (bool)notePreviewSwitchAndCheckRapidScrub;
- (bool)isRedundantForPath:(const std::filesystem::path &)_path
                      host:(const VFSHostPtr &)_host
                 unixFlags:(uint32_t)_unix_flags
                  hasFlags:(bool)_has_flags;

// Registers a non-QuickLook preview (e.g. Gallery fallback icon) so unmount cleanup and ticket
// invalidation apply uniformly.
- (uint64_t)beginExternalRequestForPath:(const std::filesystem::path &)_path host:(const VFSHostPtr &)_host;
- (void)clearDisplayedNativePath;
- (void)unpinVFSURL;

// Returns true if the request started (false if closed or redundant with active state).
- (bool)resolvePreviewForPath:(const std::filesystem::path &)_path
                         host:(const VFSHostPtr &)_host
                    unixFlags:(uint32_t)_unix_flags
                     hasFlags:(bool)_has_flags
                     debounce:(bool)_debounce
                   completion:(void (^_Nonnull)(NCQuickLookPreviewOutcome outcome, NSURL *_Nullable url))_completion;

- (NCQuickLookMountRelease)releaseIfUnderMount:(std::string_view)_mount_path;
- (void)clear;
- (void)close;

@end
