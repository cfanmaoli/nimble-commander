// Copyright (C) 2026 Michael Kazakov, The Das Commander contributors, and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#include "SystemIntegration.h"
#include <CoreServices/CoreServices.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <Utility/ObjCpp.h>

namespace nc::core {

namespace {

using Handlers = NSArray<NSDictionary<NSString *, id> *> *;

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

// Returns the stored array as it is, including entries this code does not understand, so that writing it back
// changes only the public.folder entries. Nil when the key is missing.
Handlers ReadSecureLSHandlers()
{
    const CFPropertyListRef raw = CFPreferencesCopyValue(
        g_LSHandlersKey, g_LaunchServicesDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if( raw == nullptr )
        return nil;
    NSArray *const handlers = nc::objc_cast<NSArray>(CFBridgingRelease(raw));
    return handlers != nil ? handlers : @[];
}

// Nil removes the key; any array, including an empty one, is stored as it is.
bool WriteSecureLSHandlers(Handlers _handlers)
{
    CFPreferencesSetValue(g_LSHandlersKey,
                          (__bridge CFArrayRef)_handlers,
                          g_LaunchServicesDomain,
                          kCFPreferencesCurrentUser,
                          kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(g_LaunchServicesDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

bool IsFolderEntry(id _entry)
{
    NSDictionary *const dict = nc::objc_cast<NSDictionary>(_entry);
    NSString *const content_type = nc::objc_cast<NSString>(dict[@"LSHandlerContentType"]);
    return content_type != nil && [content_type caseInsensitiveCompare:@"public.folder"] == NSOrderedSame;
}

Handlers FolderEntries(Handlers _handlers)
{
    NSMutableArray *const result = [NSMutableArray array];
    for( id entry in _handlers )
        if( IsFolderEntry(entry) )
            [result addObject:entry];
    return result;
}

// Replaces all public.folder entries with _replacement at the position of the first one (or at the end), keeping
// every other entry and its order.
Handlers ReplaceFolderEntries(Handlers _handlers, Handlers _replacement)
{
    NSMutableArray *const result = [NSMutableArray arrayWithCapacity:_handlers.count + _replacement.count];
    bool replaced = false;
    for( id entry in _handlers ) {
        if( !IsFolderEntry(entry) ) {
            [result addObject:entry];
            continue;
        }
        if( !replaced ) {
            [result addObjectsFromArray:_replacement];
            replaced = true;
        }
    }
    if( !replaced )
        [result addObjectsFromArray:_replacement];
    return result;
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

// The entries that replace ours when LSHandlers no longer equals the array written on enabling: the recorded
// snapshot entries, or a best-effort fallback to the legacy bundle ID recorded by NC Fork 2.1.0.
Handlers FolderHandlerRestoreEntries(NSUserDefaults *_defaults, NSString *_self_bundle_id)
{
    const Handlers snapshot = SystemIntegration::StoredFolderHandlerSnapshot(_defaults);
    if( snapshot != nil )
        return snapshot;
    NSString *const legacy = [_defaults stringForKey:@(SystemIntegration::g_LegacyPreviousFolderHandlerKey)];
    if( legacy.length > 0 && !BundleIDsEqual(legacy, _self_bundle_id) &&
        !BundleIDsEqual(legacy, @(SystemIntegration::g_FinderBundleID)) )
        return @[MakeFolderHandlerEntry(legacy)];
    return @[];
}

void ForgetFolderHandlerRecord(NSUserDefaults *_defaults)
{
    [_defaults removeObjectForKey:@(SystemIntegration::g_FolderHandlerSnapshotKey)];
    [_defaults removeObjectForKey:@(SystemIntegration::g_FolderHandlerOriginalKey)];
    [_defaults removeObjectForKey:@(SystemIntegration::g_FolderHandlerWrittenKey)];
}

void ForgetFolderHandlerState(NSUserDefaults *_defaults)
{
    ForgetFolderHandlerRecord(_defaults);
    [_defaults removeObjectForKey:@(SystemIntegration::g_LegacyPreviousFolderHandlerKey)];
}

// Equal LSHandlers states: both missing, or equal arrays (an empty array is not a missing key).
bool SameHandlers(Handlers _lhs, Handlers _rhs)
{
    if( _lhs == nil || _rhs == nil )
        return _lhs == nil && _rhs == nil;
    return [_lhs isEqualToArray:_rhs];
}

// A writer can change the store and still report failure (CFPreferencesSynchronize fails after
// CFPreferencesSetValue). True if the store holds _original again, confirmed by reading it back.
bool UndoFailedHandlersWrite(Handlers _original,
                             const SystemIntegration::HandlersReader &_read,
                             const SystemIntegration::HandlersWriter &_write)
{
    if( SameHandlers(_read(), _original) )
        return true;
    return _write(_original) && SameHandlers(_read(), _original);
}

NSString *ReadGlobalFileViewer()
{
    const CFPropertyListRef raw = CFPreferencesCopyValue(
        g_NSFileViewerKey, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if( raw == nullptr )
        return nil;
    NSString *const value = nc::objc_cast<NSString>(CFBridgingRelease(raw));
    return value.length > 0 ? value : nil;
}

bool WriteGlobalFileViewer(NSString *_bundle_id)
{
    const CFStringRef value = (_bundle_id.length > 0) ? (__bridge CFStringRef)_bundle_id : nullptr;
    CFPreferencesSetValue(
        g_NSFileViewerKey, value, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

NSDictionary *FileViewerRecord(NSUserDefaults *_defaults)
{
    return [_defaults dictionaryForKey:@(SystemIntegration::g_FileViewerRecordKey)];
}

// NSFileViewer in the persistent domain of _defaults itself, without NSGlobalDomain from the search list.
id OwnFileViewerValue(NSUserDefaults *_defaults, NSString *_domain)
{
    if( _domain.length == 0 )
        return nil;
    return [_defaults persistentDomainForName:_domain][@(SystemIntegration::g_FileViewerKey)];
}

// Puts back the own-domain NSFileViewer value that enabling replaced, or removes the key if there was none. Does
// nothing without a record.
void RestoreOwnFileViewer(NSUserDefaults *_defaults, NSDictionary *_record)
{
    if( _record == nil )
        return;
    const id own = _record[@"own"];
    if( own != nil )
        [_defaults setObject:own forKey:@(SystemIntegration::g_FileViewerKey)];
    else
        [_defaults removeObjectForKey:@(SystemIntegration::g_FileViewerKey)];
}

bool SameFileViewer(NSString *_lhs, NSString *_rhs)
{
    return (_lhs.length == 0 && _rhs.length == 0) || [_lhs isEqualToString:_rhs];
}

// As UndoFailedHandlersWrite, for the global NSFileViewer value.
bool UndoFailedFileViewerWrite(NSString *_original,
                               const SystemIntegration::FileViewerReader &_read,
                               const SystemIntegration::FileViewerWriter &_write)
{
    if( SameFileViewer(_read(), _original) )
        return true;
    return _write(_original) && SameFileViewer(_read(), _original);
}

} // namespace

// ============================================================================
// Default folder handler (public.folder)
// ============================================================================

NSString *SystemIntegration::CurrentFolderHandlerBundleID()
{
    if( NSString *const from_prefs = FolderHandlerInHandlers(ReadSecureLSHandlers()); from_prefs.length > 0 )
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

NSString *SystemIntegration::FolderHandlerInHandlers(NSArray<NSDictionary<NSString *, id> *> *_handlers)
{
    NSString *found = nil;
    for( id entry in _handlers ) {
        if( !IsFolderEntry(entry) )
            continue;
        NSDictionary *const dict = nc::objc_cast<NSDictionary>(entry);
        NSString *const role_all = nc::objc_cast<NSString>(dict[@"LSHandlerRoleAll"]);
        NSString *const role_viewer = nc::objc_cast<NSString>(dict[@"LSHandlerRoleViewer"]);
        NSString *const candidate = role_all.length > 0 ? role_all : role_viewer;
        if( candidate.length > 0 )
            found = candidate;
    }
    return found;
}

NSArray<NSDictionary<NSString *, id> *> *SystemIntegration::StoredFolderHandlerSnapshot(NSUserDefaults *_defaults)
{
    return [_defaults arrayForKey:@(g_FolderHandlerSnapshotKey)];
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

bool SystemIntegration::SetDefaultFolderHandler(bool _enable,
                                                NSString *_self_bundle_id,
                                                NSUserDefaults *_defaults,
                                                const HandlersReader &_read_handlers,
                                                const HandlersWriter &_write_handlers)
{
    if( _self_bundle_id.length == 0 || _defaults == nil || !_read_handlers || !_write_handlers )
        return false;

    const Handlers stored = _read_handlers(); // nil: the LSHandlers key is missing
    const Handlers current = stored ?: @[];
    const bool handled_by_self = BundleIDsEqual(FolderHandlerInHandlers(current), _self_bundle_id);

    if( _enable ) {
        // Already the handler: keep the record from the first time, which holds the state to restore.
        if( handled_by_self )
            return true;
        const Handlers written = ReplaceFolderEntries(current, @[MakeFolderHandlerEntry(_self_bundle_id)]);
        // Record before writing, since a failed write may still have changed the store.
        [_defaults setObject:FolderEntries(current) forKey:@(g_FolderHandlerSnapshotKey)];
        NSDictionary *original = @{};
        if( stored != nil )
            original = @{@"handlers": stored};
        [_defaults setObject:original forKey:@(g_FolderHandlerOriginalKey)];
        [_defaults setObject:written forKey:@(g_FolderHandlerWrittenKey)];
        if( !_write_handlers(written) ) {
            // Keep the record unless the store is confirmed to be as before, so that turning off still restores.
            if( UndoFailedHandlersWrite(stored, _read_handlers, _write_handlers) )
                ForgetFolderHandlerRecord(_defaults);
            return false;
        }
        if( !BundleIDsEqual(FolderHandlerInHandlers(_read_handlers() ?: @[]), _self_bundle_id) )
            return false;
        [_defaults removeObjectForKey:@(g_LegacyPreviousFolderHandlerKey)];
        return true;
    }

    // Another app has taken over since: leave its choice alone and drop the outdated record.
    if( !handled_by_self ) {
        ForgetFolderHandlerState(_defaults);
        return true;
    }

    // Unchanged since enabling: write the original array back as it was, with every entry in its place. Otherwise
    // keep the other changes and replace only our entry.
    NSDictionary *const original = [_defaults dictionaryForKey:@(g_FolderHandlerOriginalKey)];
    const Handlers written = [_defaults arrayForKey:@(g_FolderHandlerWrittenKey)];
    const bool unchanged = original != nil && written != nil && SameHandlers(stored, written);
    // The original array, or nil to remove the key again when it was missing.
    Handlers target = nil;
    if( unchanged )
        target = nc::objc_cast<NSArray>(original[@"handlers"]);
    else
        target = ReplaceFolderEntries(current, FolderHandlerRestoreEntries(_defaults, _self_bundle_id));
    if( !_write_handlers(target) )
        return false;
    ForgetFolderHandlerState(_defaults);
    return SameHandlers(_read_handlers(), target);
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
    if( NSDictionary *const record = FileViewerRecord(_defaults) )
        return nc::objc_cast<NSString>(record[@"global"]);
    return [_defaults stringForKey:@(g_LegacyPreviousFileViewerKey)];
}

bool SystemIntegration::SetDefaultFileViewer(bool _enable)
{
    if( _enable )
        RegisterCurrentBundleWithLaunchServices();
    return SetDefaultFileViewer(
        _enable,
        NSBundle.mainBundle.bundleIdentifier,
        NSUserDefaults.standardUserDefaults,
        NSBundle.mainBundle.bundleIdentifier,
        [] { return ReadGlobalFileViewer(); },
        [](NSString *_val) { return WriteGlobalFileViewer(_val); });
}

bool SystemIntegration::SetDefaultFileViewer(bool _enable,
                                             NSString *_self_bundle_id,
                                             NSUserDefaults *_defaults,
                                             NSString *_defaults_domain,
                                             const FileViewerReader &_read_global,
                                             const FileViewerWriter &_write_global)
{
    if( _self_bundle_id.length == 0 || _defaults == nil || _defaults_domain.length == 0 || !_read_global ||
        !_write_global )
        return false;

    NSString *const current = _read_global();
    const bool viewer_is_self = BundleIDsEqual(current, _self_bundle_id);

    if( _enable ) {
        // Already the file viewer: keep the record from the first time. A record kept after a failed write that
        // could not be undone has no own-domain override yet, so set it. Also migrate a legacy 2.1.0 record so
        // NC Fork's own "Reveal in Finder" gets the Finder override.
        if( viewer_is_self ) {
            if( FileViewerRecord(_defaults) != nil ) {
                [_defaults setObject:@(g_FinderBundleID) forKey:@(g_FileViewerKey)];
            }
            else if( NSString *const legacy = [_defaults stringForKey:@(g_LegacyPreviousFileViewerKey)];
                     legacy.length > 0 ) {
                NSMutableDictionary *const migrated = [NSMutableDictionary dictionary];
                migrated[@"global"] = legacy;
                if( const id own = OwnFileViewerValue(_defaults, _defaults_domain) )
                    migrated[@"own"] = own;
                [_defaults setObject:migrated forKey:@(g_FileViewerRecordKey)];
                [_defaults removeObjectForKey:@(g_LegacyPreviousFileViewerKey)];
                [_defaults setObject:@(g_FinderBundleID) forKey:@(g_FileViewerKey)];
            }
            return true;
        }
        // Record before writing, since a failed write may still have changed the global value. An existing record
        // means that our Finder override may be in place in our own domain (after another app took over, or after a
        // failed disable), so the own-domain value from that record is the original and is carried over.
        NSDictionary *const earlier = FileViewerRecord(_defaults);
        NSMutableDictionary *const record = [NSMutableDictionary dictionary];
        if( current.length > 0 )
            record[@"global"] = current;
        const id own = earlier != nil ? earlier[@"own"] : OwnFileViewerValue(_defaults, _defaults_domain);
        if( own != nil )
            record[@"own"] = own;
        [_defaults setObject:record forKey:@(g_FileViewerRecordKey)];
        if( !_write_global(_self_bundle_id) ) {
            // Keep the record unless the value is confirmed to be as before, so that turning off still restores.
            // Put back the earlier record (or none), since the value is confirmed to be as before.
            if( UndoFailedFileViewerWrite(current, _read_global, _write_global) ) {
                if( earlier != nil )
                    [_defaults setObject:earlier forKey:@(g_FileViewerRecordKey)];
                else
                    [_defaults removeObjectForKey:@(g_FileViewerRecordKey)];
            }
            return false;
        }
        if( !BundleIDsEqual(_read_global(), _self_bundle_id) )
            return false;
        [_defaults removeObjectForKey:@(g_LegacyPreviousFileViewerKey)];
        [_defaults setObject:@(g_FinderBundleID) forKey:@(g_FileViewerKey)];
        return true;
    }

    NSDictionary *const record = FileViewerRecord(_defaults);

    // Another app has taken over since: leave its choice alone, undo the own-domain override and drop the record.
    if( !viewer_is_self ) {
        RestoreOwnFileViewer(_defaults, record);
        [_defaults removeObjectForKey:@(g_FileViewerRecordKey)];
        [_defaults removeObjectForKey:@(g_LegacyPreviousFileViewerKey)];
        return true;
    }

    NSString *const previous = record != nil ? nc::objc_cast<NSString>(record[@"global"])
                                             : [_defaults stringForKey:@(g_LegacyPreviousFileViewerKey)];
    NSString *const restore = (previous.length > 0 && !BundleIDsEqual(previous, _self_bundle_id)) ? previous : nil;
    if( !_write_global(restore) )
        return false;
    RestoreOwnFileViewer(_defaults, record);
    [_defaults removeObjectForKey:@(g_FileViewerRecordKey)];
    [_defaults removeObjectForKey:@(g_LegacyPreviousFileViewerKey)];

    NSString *const verified = _read_global();
    if( restore == nil )
        return verified.length == 0;
    return [verified isEqualToString:restore];
}

} // namespace nc::core
