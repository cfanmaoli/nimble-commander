// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "SystemIntegration.h"
#include <CoreServices/CoreServices.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <Utility/ObjCpp.h>

namespace nc::core {

namespace {

const CFStringRef g_NSFileViewerKey = CFSTR("NSFileViewer");
const CFStringRef g_LaunchServicesDomain = CFSTR("com.apple.LaunchServices/com.apple.launchservices.secure");
const CFStringRef g_LSHandlersKey = CFSTR("LSHandlers");

UTType *FolderContentType()
{
    static UTType *const type = [UTType typeWithIdentifier:@"public.folder"];
    return type;
}

NSString *BundleIDForAppURL(NSURL *_url)
{
    if( _url == nil )
        return nil;
    return [NSBundle bundleWithURL:_url].bundleIdentifier;
}

NSArray<NSDictionary<NSString *, id> *> *ReadSecureLSHandlers()
{
    const CFPropertyListRef raw = CFPreferencesCopyValue(
        g_LSHandlersKey, g_LaunchServicesDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if( raw == nullptr )
        return @[];
    NSArray *const arr = nc::objc_cast<NSArray>((__bridge id)raw);
    NSMutableArray<NSDictionary<NSString *, id> *> *const result = [NSMutableArray arrayWithCapacity:arr.count];
    for( id entry in arr ) {
        if( NSDictionary *const dict = nc::objc_cast<NSDictionary>(entry) )
            [result addObject:dict];
    }
    CFRelease(raw);
    return result;
}

bool WriteSecureLSHandlers(NSArray<NSDictionary<NSString *, id> *> *_handlers)
{
    CFPreferencesSetValue(g_LSHandlersKey,
                          (__bridge CFArrayRef)_handlers,
                          g_LaunchServicesDomain,
                          kCFPreferencesCurrentUser,
                          kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(g_LaunchServicesDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

NSString *ExtractFolderHandlerFromLSHandlers(NSArray<NSDictionary<NSString *, id> *> *_handlers)
{
    NSString *found = nil;
    for( NSDictionary<NSString *, id> *entry in _handlers ) {
        NSString *const content_type = nc::objc_cast<NSString>(entry[@"LSHandlerContentType"]);
        if( ![content_type isEqualToString:@"public.folder"] )
            continue;
        NSString *const role_all = nc::objc_cast<NSString>(entry[@"LSHandlerRoleAll"]);
        NSString *const role_viewer = nc::objc_cast<NSString>(entry[@"LSHandlerRoleViewer"]);
        NSString *const candidate = role_all.length > 0 ? role_all : role_viewer;
        if( candidate.length > 0 )
            found = candidate;
    }
    return found;
}

bool BundleIDsEqual(NSString *_lhs, NSString *_rhs)
{
    return _lhs.length > 0 && _rhs.length > 0 && [_lhs caseInsensitiveCompare:_rhs] == NSOrderedSame;
}

NSString *CanonicalLSBundleID(NSString *_bundle_id)
{
    static NSLocale *const posix_locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    return [_bundle_id lowercaseStringWithLocale:posix_locale];
}

NSDictionary<NSString *, id> *MakeFolderHandlerEntry(NSString *_bundle_id)
{
    return @{
        @"LSHandlerContentType": @"public.folder",
        @"LSHandlerRoleAll": CanonicalLSBundleID(_bundle_id),
        @"LSHandlerPreferredVersions": @{@"LSHandlerRoleAll": @"-"},
    };
}

NSString *ReadGlobalFileViewer()
{
    const CFPropertyListRef raw = CFPreferencesCopyValue(
        g_NSFileViewerKey, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if( raw == nullptr )
        return nil;
    NSString *const value = [nc::objc_cast<NSString>((__bridge id)raw) copy];
    CFRelease(raw);
    return value.length > 0 ? value : nil;
}

bool WriteGlobalFileViewer(NSString *_bundle_id)
{
    const CFStringRef value = (_bundle_id.length > 0) ? (__bridge CFStringRef)_bundle_id : nullptr;
    CFPreferencesSetValue(
        g_NSFileViewerKey, value, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

} // namespace

// ============================================================================
// Default folder handler (public.folder)
// ============================================================================

NSString *SystemIntegration::CurrentFolderHandlerBundleID()
{
    if( NSString *const from_prefs = ExtractFolderHandlerFromLSHandlers(ReadSecureLSHandlers()); from_prefs.length > 0 )
        return from_prefs;
    UTType *const type = FolderContentType();
    if( type == nil )
        return nil;
    return BundleIDForAppURL([NSWorkspace.sharedWorkspace URLForApplicationToOpenContentType:type]);
}

bool SystemIntegration::IsDefaultFolderHandler(NSString *_self_bundle_id)
{
    if( _self_bundle_id.length == 0 )
        return false;
    return BundleIDsEqual(CurrentFolderHandlerBundleID(), _self_bundle_id);
}

NSString *SystemIntegration::StoredPreviousFolderHandler(NSUserDefaults *_defaults)
{
    return [_defaults stringForKey:@(g_PreviousFolderHandlerKey)];
}

NSString *SystemIntegration::RestoreTargetFolderHandler(NSUserDefaults *_defaults)
{
    NSString *const stored = StoredPreviousFolderHandler(_defaults);
    return stored.length > 0 ? stored : @(g_FinderBundleID);
}

void SystemIntegration::RememberPreviousFolderHandler(NSString *_bundle_id,
                                                      NSString *_self_bundle_id,
                                                      NSUserDefaults *_defaults)
{
    if( _bundle_id.length == 0 )
        return;
    if( BundleIDsEqual(_bundle_id, _self_bundle_id) )
        return;
    [_defaults setObject:_bundle_id forKey:@(g_PreviousFolderHandlerKey)];
}

void SystemIntegration::ForgetPreviousFolderHandler(NSUserDefaults *_defaults)
{
    [_defaults removeObjectForKey:@(g_PreviousFolderHandlerKey)];
}

void SystemIntegration::RegisterCurrentBundleWithLaunchServices()
{
    if( NSURL *const bundle_url = NSBundle.mainBundle.bundleURL )
        LSRegisterURL((__bridge CFURLRef)bundle_url, true);
}

bool SystemIntegration::SetDefaultFolderHandler(bool _enable)
{
    if( _enable )
        RegisterCurrentBundleWithLaunchServices();
    return SetDefaultFolderHandler(
        _enable,
        NSBundle.mainBundle.bundleIdentifier,
        NSUserDefaults.standardUserDefaults,
        [] { return ReadSecureLSHandlers(); },
        [](NSArray<NSDictionary<NSString *, id> *> *_h) { return WriteSecureLSHandlers(_h); });
}

bool SystemIntegration::SetDefaultFolderHandler(
    bool _enable,
    NSString *_self_bundle_id,
    NSUserDefaults *_defaults,
    const std::function<NSArray<NSDictionary<NSString *, id> *> *()> &_read_handlers,
    const std::function<bool(NSArray<NSDictionary<NSString *, id> *> *)> &_write_handlers)
{
    if( _self_bundle_id.length == 0 || !_read_handlers || !_write_handlers )
        return false;

    NSArray<NSDictionary<NSString *, id> *> *const current_handlers = _read_handlers() ?: @[];
    NSString *const existing_id = ExtractFolderHandlerFromLSHandlers(current_handlers);

    NSMutableArray<NSDictionary<NSString *, id> *> *const updated =
        [NSMutableArray arrayWithCapacity:current_handlers.count + 1];
    for( NSDictionary<NSString *, id> *entry in current_handlers ) {
        NSString *const content_type = nc::objc_cast<NSString>(entry[@"LSHandlerContentType"]);
        if( ![content_type isEqualToString:@"public.folder"] )
            [updated addObject:entry];
    }

    if( _enable ) {
        if( existing_id.length > 0 && !BundleIDsEqual(existing_id, _self_bundle_id) )
            RememberPreviousFolderHandler(existing_id, _self_bundle_id, _defaults);
        [updated addObject:MakeFolderHandlerEntry(_self_bundle_id)];
        if( !_write_handlers(updated) )
            return false;
        NSString *const verified = ExtractFolderHandlerFromLSHandlers(_read_handlers() ?: @[]);
        return BundleIDsEqual(verified, _self_bundle_id);
    }

    NSString *const target_id = RestoreTargetFolderHandler(_defaults);
    NSString *const effective_restore =
        (target_id.length > 0 && !BundleIDsEqual(target_id, _self_bundle_id)) ? target_id : @(g_FinderBundleID);
    [updated addObject:MakeFolderHandlerEntry(effective_restore)];
    if( !_write_handlers(updated) )
        return false;
    ForgetPreviousFolderHandler(_defaults);

    NSString *const verified = ExtractFolderHandlerFromLSHandlers(_read_handlers() ?: @[]);
    return BundleIDsEqual(verified, effective_restore);
}

// ============================================================================
// Global NSFileViewer ("Reveal in Finder")
// ============================================================================

NSString *SystemIntegration::CurrentFileViewerBundleID()
{
    return ReadGlobalFileViewer();
}

bool SystemIntegration::IsDefaultFileViewer(NSString *_self_bundle_id)
{
    if( _self_bundle_id.length == 0 )
        return false;
    return BundleIDsEqual(CurrentFileViewerBundleID(), _self_bundle_id);
}

NSString *SystemIntegration::StoredPreviousFileViewer(NSUserDefaults *_defaults)
{
    return [_defaults stringForKey:@(g_PreviousFileViewerKey)];
}

void SystemIntegration::RememberPreviousFileViewer(NSString *_bundle_id,
                                                   NSString *_self_bundle_id,
                                                   NSUserDefaults *_defaults)
{
    if( _bundle_id.length == 0 ) {
        ForgetPreviousFileViewer(_defaults);
        return;
    }
    if( BundleIDsEqual(_bundle_id, _self_bundle_id) )
        return;
    [_defaults setObject:_bundle_id forKey:@(g_PreviousFileViewerKey)];
}

void SystemIntegration::ForgetPreviousFileViewer(NSUserDefaults *_defaults)
{
    [_defaults removeObjectForKey:@(g_PreviousFileViewerKey)];
}

bool SystemIntegration::SetDefaultFileViewer(bool _enable)
{
    return SetDefaultFileViewer(
        _enable,
        NSBundle.mainBundle.bundleIdentifier,
        NSUserDefaults.standardUserDefaults,
        [] { return ReadGlobalFileViewer(); },
        [](NSString *_val) { return WriteGlobalFileViewer(_val); });
}

bool SystemIntegration::SetDefaultFileViewer(bool _enable,
                                             NSString *_self_bundle_id,
                                             NSUserDefaults *_defaults,
                                             const std::function<NSString *()> &_read_global,
                                             const std::function<bool(NSString *)> &_write_global)
{
    if( _self_bundle_id.length == 0 || !_read_global || !_write_global )
        return false;

    if( _enable ) {
        NSString *const current = _read_global();
        if( !BundleIDsEqual(current, _self_bundle_id) )
            RememberPreviousFileViewer(current, _self_bundle_id, _defaults);
        if( !_write_global(_self_bundle_id) )
            return false;
        NSString *const verified = _read_global();
        return BundleIDsEqual(verified, _self_bundle_id);
    }

    NSString *const previous = StoredPreviousFileViewer(_defaults);
    NSString *const restore_target =
        (previous.length > 0 && !BundleIDsEqual(previous, _self_bundle_id)) ? previous : nil;
    if( !_write_global(restore_target) )
        return false;
    ForgetPreviousFileViewer(_defaults);

    NSString *const verified = _read_global();
    if( restore_target == nil )
        return verified.length == 0;
    return BundleIDsEqual(verified, restore_target);
}

} // namespace nc::core
