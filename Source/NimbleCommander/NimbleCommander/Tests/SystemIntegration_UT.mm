// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <Base/algo.h>
#include <NimbleCommander/Core/SystemIntegration.h>

#define PREFIX "SystemIntegration "

using nc::core::SystemIntegration;

namespace {

NSUserDefaults *MakeIsolatedDefaults(NSString *_suite)
{
    NSUserDefaults *const defaults = [[NSUserDefaults alloc] initWithSuiteName:_suite];
    [defaults removePersistentDomainForName:_suite];
    return defaults;
}

} // namespace

TEST_CASE(PREFIX "folder handler LSHandlers update preserves unrelated entries and restores previous handler")
{
    NSString *const suite = @"io.github.cfanmaoli.NCFork.tests.SystemIntegration.folder";
    NSUserDefaults *const defaults = MakeIsolatedDefaults(suite);
    const auto cleanup = at_scope_end([&] { [defaults removePersistentDomainForName:suite]; });

    NSString *const self_id = @"io.github.cfanmaoli.NCFork";

    SECTION("No existing public.folder entry -> enable -> disable restores Finder while keeping other entries")
    {
        NSArray<NSDictionary<NSString *, id> *> *store = @[
            @{@"LSHandlerContentType": @"public.plain-text", @"LSHandlerRoleAll": @"com.apple.TextEdit"},
        ];
        auto reader = [&] { return store; };
        auto writer = [&](NSArray<NSDictionary<NSString *, id> *> *_h) {
            store = [_h copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFolderHandler(true, self_id, defaults, reader, writer));
        REQUIRE(store.count == 2);
        CHECK([store[0][@"LSHandlerContentType"] isEqualToString:@"public.plain-text"]);
        CHECK([store[1][@"LSHandlerContentType"] isEqualToString:@"public.folder"]);
        CHECK([store[1][@"LSHandlerRoleAll"] isEqualToString:@"io.github.cfanmaoli.ncfork"]);
        CHECK(SystemIntegration::StoredPreviousFolderHandler(defaults) == nil);

        CHECK(SystemIntegration::SetDefaultFolderHandler(false, self_id, defaults, reader, writer));
        REQUIRE(store.count == 2);
        CHECK([store[0][@"LSHandlerContentType"] isEqualToString:@"public.plain-text"]);
        CHECK([store[1][@"LSHandlerContentType"] isEqualToString:@"public.folder"]);
        CHECK([store[1][@"LSHandlerRoleAll"] isEqualToString:@"com.apple.finder"]);
    }

    SECTION("Existing third-party public.folder handler is remembered and restored on disable")
    {
        NSArray<NSDictionary<NSString *, id> *> *store = @[
            @{@"LSHandlerContentType": @"public.folder", @"LSHandlerRoleAll": @"com.binarynights.ForkLift"},
        ];
        auto reader = [&] { return store; };
        auto writer = [&](NSArray<NSDictionary<NSString *, id> *> *_h) {
            store = [_h copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFolderHandler(true, self_id, defaults, reader, writer));
        REQUIRE(store.count == 1);
        CHECK([store[0][@"LSHandlerRoleAll"] isEqualToString:@"io.github.cfanmaoli.ncfork"]);
        CHECK([SystemIntegration::StoredPreviousFolderHandler(defaults) isEqualToString:@"com.binarynights.ForkLift"]);

        // Re-enabling must not overwrite stored previous with self (even when store has lowercase id).
        CHECK(SystemIntegration::SetDefaultFolderHandler(true, self_id, defaults, reader, writer));
        CHECK([SystemIntegration::StoredPreviousFolderHandler(defaults) isEqualToString:@"com.binarynights.ForkLift"]);

        CHECK(SystemIntegration::SetDefaultFolderHandler(false, self_id, defaults, reader, writer));
        REQUIRE(store.count == 1);
        CHECK([store[0][@"LSHandlerRoleAll"] isEqualToString:@"com.binarynights.forklift"]);
        CHECK(SystemIntegration::StoredPreviousFolderHandler(defaults) == nil);
    }

    SECTION("Write failure returns false without mutating store")
    {
        NSArray<NSDictionary<NSString *, id> *> *store = @[
            @{@"LSHandlerContentType": @"public.folder", @"LSHandlerRoleAll": @"com.apple.finder"},
        ];
        auto reader = [&] { return store; };
        auto failing_writer = [](NSArray<NSDictionary<NSString *, id> *> *) { return false; };

        CHECK_FALSE(SystemIntegration::SetDefaultFolderHandler(true, self_id, defaults, reader, failing_writer));
        CHECK([store[0][@"LSHandlerRoleAll"] isEqualToString:@"com.apple.finder"]);
    }
}

TEST_CASE(PREFIX "NSFileViewer enable, preserve previous, restore, and failure handling")
{
    NSString *const suite = @"io.github.cfanmaoli.NCFork.tests.SystemIntegration.fileviewer";
    NSUserDefaults *const defaults = MakeIsolatedDefaults(suite);
    const auto cleanup = at_scope_end([&] { [defaults removePersistentDomainForName:suite]; });

    NSString *const self_id = @"io.github.cfanmaoli.NCFork";

    SECTION("Unset NSGlobalDomain NSFileViewer -> enable -> disable deletes key")
    {
        NSString *global_val = nil;
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            global_val = [_v copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFileViewer(true, self_id, defaults, reader, writer));
        REQUIRE(global_val != nil);
        CHECK([global_val isEqualToString:self_id]);
        CHECK(SystemIntegration::StoredPreviousFileViewer(defaults) == nil);

        CHECK(SystemIntegration::SetDefaultFileViewer(false, self_id, defaults, reader, writer));
        CHECK(global_val == nil);
        CHECK(SystemIntegration::StoredPreviousFileViewer(defaults) == nil);
    }

    SECTION("Existing third-party NSFileViewer is preserved and restored on disable")
    {
        NSString *global_val = @"com.binarynights.ForkLift";
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            global_val = [_v copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFileViewer(true, self_id, defaults, reader, writer));
        CHECK([global_val isEqualToString:self_id]);
        CHECK([SystemIntegration::StoredPreviousFileViewer(defaults) isEqualToString:@"com.binarynights.ForkLift"]);

        CHECK(SystemIntegration::SetDefaultFileViewer(true, self_id, defaults, reader, writer));
        CHECK([SystemIntegration::StoredPreviousFileViewer(defaults) isEqualToString:@"com.binarynights.ForkLift"]);

        CHECK(SystemIntegration::SetDefaultFileViewer(false, self_id, defaults, reader, writer));
        CHECK([global_val isEqualToString:@"com.binarynights.ForkLift"]);
        CHECK(SystemIntegration::StoredPreviousFileViewer(defaults) == nil);
    }

    SECTION("Write failure returns false and leaves stored state intact")
    {
        NSString *global_val = @"com.binarynights.ForkLift";
        auto reader = [&] { return global_val; };
        auto failing_writer = [](NSString *) { return false; };

        CHECK_FALSE(SystemIntegration::SetDefaultFileViewer(true, self_id, defaults, reader, failing_writer));
        CHECK([global_val isEqualToString:@"com.binarynights.ForkLift"]);
    }
}
