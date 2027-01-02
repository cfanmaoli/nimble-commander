// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "CompressionOptions.h"
#include <Cocoa/Cocoa.h>
#include <VFS/VFS.h>

@interface NCOpsCompressDialog : NSWindowController <NSTextFieldDelegate>

- (instancetype)initWithItems:(const std::vector<VFSListingItem> &)_source_items
               destinationVFS:(const VFSHostPtr &)_destination_host
           initialDestination:(const std::string &)_initial_destination
               initialOptions:(nc::ops::CompressionOptions)_initial_options;

// Convenience initializer kept for callers/tests that only specify whether password encryption is allowed.
- (instancetype)initWithItems:(const std::vector<VFSListingItem> &)_source_items
               destinationVFS:(const VFSHostPtr &)_destination_host
           initialDestination:(const std::string &)_initial_destination
               allowsPassword:(bool)_allows_password;

@property(readonly, nonatomic) const std::string &destination;
@property(readonly, nonatomic) const std::string &password;
@property(readonly, nonatomic) nc::ops::CompressionOptions options;

@end
