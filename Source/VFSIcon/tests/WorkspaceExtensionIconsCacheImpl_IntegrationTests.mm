// Copyright (C) 2018-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <VFSIcon/WorkspaceExtensionIconsCacheImpl.h>
#include <Utility/UTIImpl.h>
#include <Cocoa/Cocoa.h>

using namespace nc::vfsicon;
using nc::utility::UTIDBImpl;

TEST_CASE("WorkspaceExtensionIconsCacheImpl is initially empty")
{
    const UTIDBImpl utidb;
    const WorkspaceExtensionIconsCacheImpl cache{utidb};
    CHECK(cache.CachedIconForExtension("jpg") == nil);
}

TEST_CASE("WorkspaceExtensionIconsCacheImpl produces an image for a valid extension")
{
    const UTIDBImpl utidb;
    WorkspaceExtensionIconsCacheImpl cache{utidb};
    CHECK(cache.IconForExtension("jpg") != nil);
}

TEST_CASE("WorkspaceExtensionIconsCacheImpl caches the produced result")
{
    const UTIDBImpl utidb;
    WorkspaceExtensionIconsCacheImpl cache{utidb};
    cache.IconForExtension("jpg");
    CHECK(cache.CachedIconForExtension("jpg") != nil);
}

TEST_CASE("WorkspaceExtensionIconsCacheImpl doesn't produces an image for invalid extensions")
{
    const UTIDBImpl utidb;
    WorkspaceExtensionIconsCacheImpl cache{utidb};
    CHECK(cache.IconForExtension("zxcdsfjkhsbvfwefuvksdvf34534sdf") == nil);
}

TEST_CASE("WorkspaceExtensionIconsCacheImpl provides default images")
{
    const UTIDBImpl utidb;
    const WorkspaceExtensionIconsCacheImpl cache{utidb};
    CHECK(cache.GenericFileIcon() != nil);
    CHECK(cache.GenericFolderIcon() != nil);
}

TEST_CASE("WorkspaceExtensionIconsCacheImpl handles non-UTF-8 extension without throwing")
{
    const UTIDBImpl utidb;
    WorkspaceExtensionIconsCacheImpl cache{utidb};
    CHECK(cache.IconForExtension("\xff\xfe") == nil);
}

TEST_CASE("WorkspaceExtensionIconsCacheImpl materializes exact-bucket bitmaps for extensions")
{
    const UTIDBImpl utidb;
    WorkspaceExtensionIconsCacheImpl cache{utidb};
    NSImage *const small = cache.IconForExtension("jpg", 32);
    REQUIRE(small != nil);
    NSRect r32 = NSMakeRect(0, 0, 32, 32);
    const CGImageRef cg32 = [small CGImageForProposedRect:&r32
                                                  context:nil
                                                    hints:@{NSImageHintCTM: [NSAffineTransform transform]}];
    REQUIRE(cg32 != nullptr);
    CHECK(std::max(CGImageGetWidth(cg32), CGImageGetHeight(cg32)) == 32);

    NSImage *const large = cache.IconForExtension("jpg", 256);
    REQUIRE(large != nil);
    CHECK(large != small);
    NSRect r256 = NSMakeRect(0, 0, 256, 256);
    const CGImageRef cg256 = [large CGImageForProposedRect:&r256
                                                   context:nil
                                                     hints:@{NSImageHintCTM: [NSAffineTransform transform]}];
    REQUIRE(cg256 != nullptr);
    CHECK(std::max(CGImageGetWidth(cg256), CGImageGetHeight(cg256)) == 256);
}
