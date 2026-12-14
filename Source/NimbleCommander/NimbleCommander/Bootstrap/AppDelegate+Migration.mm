// Copyright (C) 2016-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "AppDelegate+Migration.h"
#include <Base/debug.h>

namespace {

NSString *const g_LegacyBundleID = @"info.filesmanager.Files";
NSString *const g_MigrationDoneKey = @"nc.migration.bundleIdV1Done";

bool ShouldMigrateKey(NSString *_key)
{
    if( _key.length == 0 )
        return false;
    if( [_key isEqualToString:@"FilePanelsCommandPaletteUsage"] ||
        [_key isEqualToString:@"FilePanelsOpenWithAppPickerRecentApplications"] )
        return true;
    if( [_key hasPrefix:@"NSWindow Frame "] || [_key hasPrefix:@"nc."] )
        return true;
    return false;
}

} // namespace

@implementation NCAppDelegate (Migration)

- (void)migrateLegacyBundleDefaultsIfNeeded
{
    if( nc::base::AmISandboxed() )
        return;

    NSUserDefaults *const defaults = NSUserDefaults.standardUserDefaults;
    if( [defaults boolForKey:g_MigrationDoneKey] )
        return;

    NSString *const current_id = NSBundle.mainBundle.bundleIdentifier;
    if( current_id.length == 0 || [current_id isEqualToString:g_LegacyBundleID] ) {
        [defaults setBool:YES forKey:g_MigrationDoneKey];
        return;
    }

    NSDictionary<NSString *, id> *const legacy = [defaults persistentDomainForName:g_LegacyBundleID];
    if( legacy.count > 0 ) {
        for( NSString *const key in legacy ) {
            if( !ShouldMigrateKey(key) )
                continue;
            if( [defaults objectForKey:key] != nil )
                continue;
            [defaults setObject:legacy[key] forKey:key];
        }
    }

    [defaults setBool:YES forKey:g_MigrationDoneKey];
}

@end
