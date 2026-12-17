// Copyright (C) 2026 Michael Kazakov, The Das Commander contributors, and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
// Every test passes fake readers and writers and its own defaults suite, so no test changes Launch Services or
// NSFileViewer on the machine.
#include "Tests.h"
#include <Base/algo.h>
#include <NimbleCommander/Core/SystemIntegration.h>

#define PREFIX "SystemIntegration "

using nc::core::SystemIntegration;

namespace {

using Handlers = NSArray<NSDictionary<NSString *, id> *> *;

// Mixed case, so that the tests notice where bundle IDs must be compared without regard to case.
NSString *const g_SelfID = @"io.github.cfanmaoli.NCFork.Tests";
NSString *const g_SelfLSID = @"io.github.cfanmaoli.ncfork.tests";

NSUserDefaults *MakeIsolatedDefaults(NSString *_suite)
{
    NSUserDefaults *const defaults = [[NSUserDefaults alloc] initWithSuiteName:_suite];
    [defaults removePersistentDomainForName:_suite];
    return defaults;
}

NSDictionary<NSString *, id> *TextEditEntry()
{
    return @{@"LSHandlerContentType": @"public.plain-text", @"LSHandlerRoleAll": @"com.apple.TextEdit"};
}

NSDictionary<NSString *, id> *SafariEntry()
{
    return @{@"LSHandlerURLScheme": @"https", @"LSHandlerRoleAll": @"com.apple.Safari"};
}

NSDictionary<NSString *, id> *ForkLiftEntry()
{
    return @{
        @"LSHandlerContentType": @"public.folder",
        @"LSHandlerRoleAll": @"com.binarynights.ForkLift-3",
        @"LSHandlerRoleViewer": @"com.binarynights.ForkLift-3",
        @"LSHandlerPreferredVersions": @{@"LSHandlerRoleAll": @"-"},
    };
}

NSDictionary<NSString *, id> *PathFinderEntry()
{
    return @{@"LSHandlerContentType": @"public.folder", @"LSHandlerRoleViewer": @"com.cocoatech.PathFinder"};
}

} // namespace

TEST_CASE(PREFIX "folder handler restores the exact earlier LSHandlers entries")
{
    NSString *const suite = @"io.github.cfanmaoli.ncfork.tests.SystemIntegration.folder";
    NSUserDefaults *const defaults = MakeIsolatedDefaults(suite);
    const auto cleanup = at_scope_end([&] { [defaults removePersistentDomainForName:suite]; });

    SECTION("No earlier public.folder entry: turning off removes ours and keeps the other entries")
    {
        const Handlers original = @[TextEditEntry(), SafariEntry()];
        Handlers store = original;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            store = [_h copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        REQUIRE(store.count == 3);
        CHECK([store[0] isEqualToDictionary:TextEditEntry()]);
        CHECK([store[1] isEqualToDictionary:SafariEntry()]);
        CHECK([store[2][@"LSHandlerContentType"] isEqualToString:@"public.folder"]);
        CHECK([store[2][@"LSHandlerRoleAll"] isEqualToString:g_SelfLSID]);
        CHECK([SystemIntegration::FolderHandlerInHandlers(store) isEqualToString:g_SelfLSID]);
        const Handlers snapshot = SystemIntegration::StoredFolderHandlerSnapshot(defaults);
        REQUIRE(snapshot != nil);
        CHECK(snapshot.count == 0);

        CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
        CHECK([store isEqualToArray:original]);
        CHECK(SystemIntegration::FolderHandlerInHandlers(store) == nil);
        CHECK(SystemIntegration::StoredFolderHandlerSnapshot(defaults) == nil);
    }

    SECTION("An earlier third-party entry is put back verbatim and in place, also after enabling twice")
    {
        const Handlers original = @[TextEditEntry(), ForkLiftEntry(), SafariEntry()];
        Handlers store = original;
        int writes = 0;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            ++writes;
            store = [_h copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        REQUIRE(store.count == 3);
        CHECK([store[1][@"LSHandlerRoleAll"] isEqualToString:g_SelfLSID]);
        CHECK([SystemIntegration::StoredFolderHandlerSnapshot(defaults) isEqualToArray:@[ForkLiftEntry()]]);
        CHECK(writes == 1);

        // Already the handler (stored in lower case): the record of the earlier handler stays and nothing is written.
        CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        CHECK(writes == 1);
        CHECK([SystemIntegration::StoredFolderHandlerSnapshot(defaults) isEqualToArray:@[ForkLiftEntry()]]);

        CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
        CHECK([store isEqualToArray:original]);
        CHECK(SystemIntegration::StoredFolderHandlerSnapshot(defaults) == nil);
    }

    SECTION("A failed write changes and records nothing; a failed restore keeps the record for a retry")
    {
        const Handlers original = @[ForkLiftEntry()];
        Handlers store = original;
        bool fail = true;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            if( fail )
                return false;
            store = [_h copy];
            return true;
        };

        CHECK_FALSE(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        CHECK([store isEqualToArray:original]);
        CHECK(SystemIntegration::StoredFolderHandlerSnapshot(defaults) == nil);

        fail = false;
        CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        fail = true;
        CHECK_FALSE(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
        CHECK([SystemIntegration::FolderHandlerInHandlers(store) isEqualToString:g_SelfLSID]);
        CHECK([SystemIntegration::StoredFolderHandlerSnapshot(defaults) isEqualToArray:@[ForkLiftEntry()]]);

        fail = false;
        CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
        CHECK([store isEqualToArray:original]);
    }

    SECTION("Several earlier folder entries come back in their places")
    {
        const Handlers original = @[ForkLiftEntry(), TextEditEntry(), PathFinderEntry()];
        Handlers store = original;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            store = [_h copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        REQUIRE(store.count == 2);
        CHECK([store[0][@"LSHandlerRoleAll"] isEqualToString:g_SelfLSID]);
        CHECK([store[1] isEqualToDictionary:TextEditEntry()]);

        SECTION("Unchanged since: the original array is written back exactly")
        {
            CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
            CHECK([store isEqualToArray:original]);
        }
        SECTION("An unrelated entry changed since: it is kept and the earlier entries replace ours")
        {
            store = [store arrayByAddingObject:SafariEntry()];
            CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
            const Handlers expected = @[ForkLiftEntry(), PathFinderEntry(), TextEditEntry(), SafariEntry()];
            CHECK([store isEqualToArray:expected]);
        }
        CHECK(SystemIntegration::StoredFolderHandlerSnapshot(defaults) == nil);
        CHECK([defaults objectForKey:@(SystemIntegration::g_FolderHandlerOriginalKey)] == nil);
        CHECK([defaults objectForKey:@(SystemIntegration::g_FolderHandlerWrittenKey)] == nil);
    }

    SECTION("A write that changes the store and then fails is undone, and the record is dropped")
    {
        const Handlers original = @[TextEditEntry(), ForkLiftEntry()];
        Handlers store = original;
        int calls = 0;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            ++calls;
            store = [_h copy];
            return calls != 1; // the first write changes the store, then reports failure
        };

        CHECK_FALSE(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        CHECK(calls == 2);
        CHECK([store isEqualToArray:original]);
        CHECK(SystemIntegration::StoredFolderHandlerSnapshot(defaults) == nil);
        CHECK([defaults objectForKey:@(SystemIntegration::g_FolderHandlerOriginalKey)] == nil);

        CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
        CHECK([store isEqualToArray:original]);
    }

    SECTION("A write that changes the store and fails, with a failed undo, keeps the record for later")
    {
        const Handlers original = @[TextEditEntry(), ForkLiftEntry()];
        Handlers store = original;
        bool broken = true;
        bool changed_once = false;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            if( broken ) {
                if( !changed_once )
                    store = [_h copy]; // changes the store once, then every write fails without effect
                changed_once = true;
                return false;
            }
            store = [_h copy];
            return true;
        };

        CHECK_FALSE(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        CHECK([SystemIntegration::FolderHandlerInHandlers(store) isEqualToString:g_SelfLSID]);
        CHECK([SystemIntegration::StoredFolderHandlerSnapshot(defaults) isEqualToArray:@[ForkLiftEntry()]]);
        broken = false;

        SECTION("Turning off later restores the original")
        {
            CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
            CHECK([store isEqualToArray:original]);
        }
        SECTION("Turning on later keeps the record, and turning off then restores the original")
        {
            CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
            CHECK([SystemIntegration::StoredFolderHandlerSnapshot(defaults) isEqualToArray:@[ForkLiftEntry()]]);
            CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
            CHECK([store isEqualToArray:original]);
        }
    }

    SECTION("A missing LSHandlers key and a present empty array stay distinct")
    {
        // The fakes model the real reader and writer: nil is a missing key, and an empty array is stored as it is.
        for( const bool missing : {true, false} ) {
            CAPTURE(missing);
            const Handlers initial = missing ? nil : @[];
            const auto check_initial = [&](Handlers _store) {
                if( missing )
                    return _store == nil;
                return _store != nil && _store.count == 0;
            };

            // Turned on and off.
            Handlers store = initial;
            auto reader = [&] { return store; };
            auto writer = [&](Handlers _h) {
                store = [_h copy];
                return true;
            };
            CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
            CHECK(store.count == 1);
            CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
            CHECK(check_initial(store));

            // A write that changes the store and then fails is undone to the same state.
            store = initial;
            int calls = 0;
            auto failing_once = [&](Handlers _h) {
                ++calls;
                store = [_h copy];
                return calls != 1;
            };
            CHECK_FALSE(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, failing_once));
            CHECK(calls == 2);
            CHECK(check_initial(store));
            CHECK(SystemIntegration::StoredFolderHandlerSnapshot(defaults) == nil);
        }
    }

    SECTION("An undo that leaves an empty array where the key was missing keeps the record")
    {
        Handlers store = nil;
        int calls = 0;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            ++calls;
            store = calls == 1 ? [_h copy] : @[]; // the undo empties the array instead of removing the key
            return calls != 1;
        };
        CHECK_FALSE(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        REQUIRE(store != nil);
        CHECK(store.count == 0);
        CHECK(SystemIntegration::StoredFolderHandlerSnapshot(defaults) != nil);
    }

    SECTION("When another app has taken over, turning off leaves its entry alone")
    {
        Handlers store = @[TextEditEntry()];
        int writes = 0;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            ++writes;
            store = [_h copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        const Handlers taken_over = @[TextEditEntry(), ForkLiftEntry()];
        store = taken_over;

        CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
        CHECK(writes == 1);
        CHECK([store isEqualToArray:taken_over]);
        CHECK(SystemIntegration::StoredFolderHandlerSnapshot(defaults) == nil);
    }

    SECTION("A switch enabled by NC Fork 2.1.0 falls back to the legacy recorded bundle ID")
    {
        Handlers store =
            @[TextEditEntry(), @{@"LSHandlerContentType": @"public.folder", @"LSHandlerRoleAll": g_SelfLSID}];
        int writes = 0;
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            ++writes;
            store = [_h copy];
            return true;
        };
        [defaults setObject:@"com.binarynights.ForkLift-3"
                     forKey:@(SystemIntegration::g_LegacyPreviousFolderHandlerKey)];

        CHECK(SystemIntegration::SetDefaultFolderHandler(true, g_SelfID, defaults, reader, writer));
        CHECK(writes == 0);

        CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
        REQUIRE(store.count == 2);
        CHECK([store[0] isEqualToDictionary:TextEditEntry()]);
        CHECK([store[1][@"LSHandlerRoleAll"] isEqualToString:@"com.binarynights.forklift-3"]);
        CHECK([defaults objectForKey:@(SystemIntegration::g_LegacyPreviousFolderHandlerKey)] == nil);
    }

    SECTION("A switch enabled by NC Fork 2.1.0 over Finder or with no legacy record removes our entry")
    {
        Handlers store = @[@{@"LSHandlerContentType": @"public.folder", @"LSHandlerRoleAll": g_SelfLSID}];
        auto reader = [&] { return store; };
        auto writer = [&](Handlers _h) {
            store = [_h copy];
            return true;
        };
        SECTION("Legacy Finder record")
        {
            [defaults setObject:@"com.apple.finder" forKey:@(SystemIntegration::g_LegacyPreviousFolderHandlerKey)];
        }
        SECTION("No legacy record")
        {
        }

        CHECK(SystemIntegration::SetDefaultFolderHandler(false, g_SelfID, defaults, reader, writer));
        CHECK(store.count == 0);
        CHECK([defaults objectForKey:@(SystemIntegration::g_LegacyPreviousFolderHandlerKey)] == nil);
    }
}

TEST_CASE(PREFIX "NSFileViewer restores the exact earlier value")
{
    NSString *const suite = @"io.github.cfanmaoli.ncfork.tests.SystemIntegration.fileviewer";
    NSUserDefaults *const defaults = MakeIsolatedDefaults(suite);
    const auto cleanup = at_scope_end([&] { [defaults removePersistentDomainForName:suite]; });
    // Read the suite's own domain: the defaults search list also includes NSGlobalDomain, where the machine's real
    // NSFileViewer may be set.
    const auto own_value = [&]() -> id {
        return [defaults persistentDomainForName:suite][@(SystemIntegration::g_FileViewerKey)];
    };

    SECTION("Unset before: turning off deletes the key again")
    {
        NSString *global_val = nil;
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            global_val = [_v copy];
            return true;
        };

        REQUIRE(own_value() == nil);
        CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
        CHECK([global_val isEqualToString:g_SelfID]);
        CHECK(SystemIntegration::StoredPreviousFileViewer(defaults) == nil);
        // NC Fork's own "Reveal in Finder" keeps going to Finder.
        CHECK([own_value() isEqual:@"com.apple.finder"]);

        CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
        CHECK(global_val == nil);
        CHECK(SystemIntegration::StoredPreviousFileViewer(defaults) == nil);
        CHECK(own_value() == nil);
    }

    SECTION("A third-party file viewer is put back with its exact spelling, also after enabling twice")
    {
        NSString *global_val = @"com.binarynights.ForkLift-3";
        int writes = 0;
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            ++writes;
            global_val = [_v copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
        CHECK([SystemIntegration::StoredPreviousFileViewer(defaults) isEqualToString:@"com.binarynights.ForkLift-3"]);

        global_val = g_SelfLSID; // compared without regard to case
        CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
        CHECK(writes == 1);
        CHECK([SystemIntegration::StoredPreviousFileViewer(defaults) isEqualToString:@"com.binarynights.ForkLift-3"]);

        CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
        CHECK([global_val isEqualToString:@"com.binarynights.ForkLift-3"]);
        CHECK(SystemIntegration::StoredPreviousFileViewer(defaults) == nil);
        CHECK(own_value() == nil);
    }

    SECTION("A failed write changes and records nothing")
    {
        NSString *global_val = @"com.binarynights.ForkLift-3";
        auto reader = [&] { return global_val; };
        auto failing_writer = [](NSString *) { return false; };

        CHECK_FALSE(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, failing_writer));
        CHECK([global_val isEqualToString:@"com.binarynights.ForkLift-3"]);
        CHECK(SystemIntegration::StoredPreviousFileViewer(defaults) == nil);
        CHECK(own_value() == nil);
    }

    SECTION("An app-local NSFileViewer value is put back after the Finder override")
    {
        [defaults setObject:@"com.cocoatech.PathFinder" forKey:@(SystemIntegration::g_FileViewerKey)];
        NSString *global_val = nil;
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            global_val = [_v copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
        CHECK([own_value() isEqual:@"com.apple.finder"]);

        SECTION("Turned off")
        {
            CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
            CHECK(global_val == nil);
        }
        SECTION("Turned off after another app took over")
        {
            global_val = @"com.binarynights.ForkLift-3";
            CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
            CHECK([global_val isEqualToString:@"com.binarynights.ForkLift-3"]);
        }
        CHECK([own_value() isEqual:@"com.cocoatech.PathFinder"]);
    }

    SECTION("Enabling again keeps the original own-domain value")
    {
        NSString *const originals[] = {nil, @"com.cocoatech.PathFinder"};
        for( NSString *const &original_own : originals ) {
            CAPTURE(original_own == nil);
            const auto own_is_original = [&] {
                return original_own == nil ? own_value() == nil : [own_value() isEqual:original_own];
            };
            const auto reset = [&] {
                [defaults removePersistentDomainForName:suite];
                if( original_own != nil )
                    [defaults setObject:original_own forKey:@(SystemIntegration::g_FileViewerKey)];
            };
            NSString *global_val = nil;
            bool fail = false;
            auto reader = [&] { return global_val; };
            auto writer = [&](NSString *_v) {
                global_val = [_v copy];
                return !fail; // a failing write still changes the value
            };

            // Another app takes over, then NC Fork is enabled again.
            reset();
            global_val = nil;
            CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
            global_val = @"com.binarynights.ForkLift-3";
            CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
            CHECK([own_value() isEqual:@"com.apple.finder"]);
            CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
            CHECK([global_val isEqualToString:@"com.binarynights.ForkLift-3"]);
            CHECK(own_is_original());

            // A disable whose write changes the value but reports failure, then enable and disable.
            reset();
            global_val = @"com.binarynights.ForkLift-3";
            CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
            fail = true;
            CHECK_FALSE(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
            CHECK([global_val isEqualToString:@"com.binarynights.ForkLift-3"]);
            CHECK([own_value() isEqual:@"com.apple.finder"]);
            fail = false;
            CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
            CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
            CHECK([global_val isEqualToString:@"com.binarynights.ForkLift-3"]);
            CHECK(own_is_original());
        }
    }

    SECTION("A write that changes the value and then fails is undone, and the record is dropped")
    {
        NSString *global_val = @"com.cocoatech.PathFinder";
        int calls = 0;
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            ++calls;
            global_val = [_v copy];
            return calls != 1; // the first write changes the value, then reports failure
        };

        CHECK_FALSE(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
        CHECK(calls == 2);
        CHECK([global_val isEqualToString:@"com.cocoatech.PathFinder"]);
        CHECK([defaults objectForKey:@(SystemIntegration::g_FileViewerRecordKey)] == nil);
        CHECK(own_value() == nil);

        CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
        CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
        CHECK([global_val isEqualToString:@"com.cocoatech.PathFinder"]);
    }

    SECTION("A write that changes the value and fails, with a failed undo, keeps the record for later")
    {
        NSString *global_val = @"com.cocoatech.PathFinder";
        bool broken = true;
        bool changed_once = false;
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            if( broken ) {
                if( !changed_once )
                    global_val = [_v copy]; // changes the value once, then every write fails without effect
                changed_once = true;
                return false;
            }
            global_val = [_v copy];
            return true;
        };

        CHECK_FALSE(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
        CHECK([global_val isEqualToString:g_SelfID]);
        CHECK([SystemIntegration::StoredPreviousFileViewer(defaults) isEqualToString:@"com.cocoatech.PathFinder"]);
        broken = false;

        SECTION("Turning off later restores the earlier viewer")
        {
            CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
        }
        SECTION("Turning on later keeps the record, and turning off then restores the earlier viewer")
        {
            CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
            CHECK([SystemIntegration::StoredPreviousFileViewer(defaults) isEqualToString:@"com.cocoatech.PathFinder"]);
            CHECK([own_value() isEqual:@"com.apple.finder"]);
            CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
        }
        CHECK([global_val isEqualToString:@"com.cocoatech.PathFinder"]);
        CHECK(own_value() == nil);
    }

    SECTION("When another app has taken over, turning off leaves it alone")
    {
        NSString *global_val = nil;
        int writes = 0;
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            ++writes;
            global_val = [_v copy];
            return true;
        };

        CHECK(SystemIntegration::SetDefaultFileViewer(true, g_SelfID, defaults, suite, reader, writer));
        global_val = @"com.cocoatech.PathFinder";

        CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
        CHECK(writes == 1);
        CHECK([global_val isEqualToString:@"com.cocoatech.PathFinder"]);
        CHECK(own_value() == nil);
    }

    SECTION("A switch enabled by NC Fork 2.1.0 falls back to the legacy previous NSFileViewer key")
    {
        NSString *global_val = g_SelfID;
        auto reader = [&] { return global_val; };
        auto writer = [&](NSString *_v) {
            global_val = [_v copy];
            return true;
        };
        [defaults setObject:@"com.binarynights.ForkLift-3" forKey:@(SystemIntegration::g_LegacyPreviousFileViewerKey)];

        CHECK([SystemIntegration::StoredPreviousFileViewer(defaults) isEqualToString:@"com.binarynights.ForkLift-3"]);
        CHECK(SystemIntegration::SetDefaultFileViewer(false, g_SelfID, defaults, suite, reader, writer));
        CHECK([global_val isEqualToString:@"com.binarynights.ForkLift-3"]);
        CHECK([defaults objectForKey:@(SystemIntegration::g_LegacyPreviousFileViewerKey)] == nil);
    }
}
