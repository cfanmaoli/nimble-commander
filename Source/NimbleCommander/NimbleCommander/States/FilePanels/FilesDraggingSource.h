// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS.h>
#include <VFS/Native.h>
#include <Cocoa/Cocoa.h>
#include <functional>
#include <string>
#include <string_view>
#include <vector>
@class PanelController;

@interface PanelDraggingItem : NSPasteboardItem

@property(nonatomic, readonly) const VFSListingItem &item;
@property(nonatomic) NSImage *icon;

- (PanelDraggingItem *)initWithItem:(const VFSListingItem &)_item;
- (void)reset;

@end

@interface PanelDraggingFilePromiseProvider : NSFilePromiseProvider <NSFilePromiseProviderDelegate>
- (instancetype)initWithItem:(const VFSListingItem &)_item nativeHost:(const VFSHostPtr &)_native_host;
@end

@interface PanelDraggingFileURLWriter : NSObject <NSPasteboardWriting>
- (instancetype)initWithURL:(NSURL *)_url includePrivateUTI:(bool)_include_private;
@end

@interface FilesDraggingSource : NSObject <NSDraggingSource>

+ (NSString *)privateDragUTI;
+ (NSString *)fileURLsPromiseDragUTI;
+ (NSString *)fileURLsDragUTI;

@property(nonatomic, readonly, weak) PanelController *sourceController;
@property(nonatomic, readonly) bool areAllHostsWriteable;
@property(nonatomic, readonly) bool areAllHostsNative;
@property(nonatomic, readonly) bool allowExternalDrop;
@property(nonatomic, readonly) bool hasCommonDirectory;
@property(nonatomic, readonly) const VFSHostPtr &commonHost;
@property(nonatomic, readonly) const std::string &commonDirectory;
@property(nonatomic, readonly) const std::vector<VFSListingItem> &items;
@property(nonatomic, readonly) const std::vector<std::string> &uniqueItemDirectories;
@property(nonatomic) bool prefersCopyByDefault;
@property(nonatomic) bool handledLocally;
@property(nonatomic) std::function<void(std::vector<std::string>)> onMoveCompleted;

- (FilesDraggingSource *)initWithSourceController:(PanelController *)_controller;
- (void)addItem:(PanelDraggingItem *)_item;
- (void)setItems:(std::vector<VFSListingItem>)_items allowExternalDrop:(bool)_allow_external;

// O(1) hash lookup against directories containing dragged items.
- (bool)containsItemInDirectory:(std::string_view)_dir_path host:(const VFSHostPtr &)_host;
// O(1) hash lookup against directories included in the drag (paths with trailing '/').
- (bool)containsDraggedDirectoryWithTrailingSlash:(std::string_view)_dir_path_with_slash host:(const VFSHostPtr &)_host;

@end
