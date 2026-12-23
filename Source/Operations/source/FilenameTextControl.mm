// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FilenameTextControl.h"
#include "Internal.h"
#include <AppKit/AppKit.h>
#include <Base/dispatch_cpp.h>
#include <Utility/ObjCpp.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <filesystem>

static constexpr size_t g_MaxAutoCompletionMenuItems = 200;
static constexpr size_t g_MaxAutoCompletionCustomIcons = 16;

@implementation NCFilepathAutoCompletionDelegate {
    NSMenu *m_Menu;
    NSTextView *m_TextView;
    std::shared_ptr<nc::ops::DirectoryPathAutoCompetion> m_Completion;
    uint64_t m_CompletionGeneration;
}

@synthesize completion = m_Completion;
@synthesize isNativeVFS;

- (BOOL)control:(NSControl *)_control textView:(NSTextView *)_text_view doCommandBySelector:(SEL)_command_selector
{
    assert(m_Completion);

    if( _command_selector != @selector(complete:) ) {
        return false;
    }

    NSString *const original_str = [_text_view.string copy] ?: @"";
    const std::string current_path = original_str.fileSystemRepresentationSafe;
    const auto completion = m_Completion;
    const uint64_t gen = ++m_CompletionGeneration;
    __weak NCFilepathAutoCompletionDelegate *const weak_self = self;
    __weak NSControl *const weak_control = _control;
    __weak NSTextView *const weak_text_view = _text_view;

    dispatch_to_background([weak_self, weak_control, weak_text_view, completion, current_path, original_str, gen] {
        std::vector<std::string> completions;
        @autoreleasepool {
            completions = completion->PossibleCompletions(current_path);
        }
        dispatch_to_main_queue([weak_self,
                                weak_control,
                                weak_text_view,
                                completions = std::move(completions),
                                current_path,
                                original_str,
                                gen]() mutable {
            NCFilepathAutoCompletionDelegate *const me = weak_self;
            NSControl *const control = weak_control;
            NSTextView *const text_view = weak_text_view;
            if( me == nil || control == nil || text_view == nil || me->m_CompletionGeneration != gen ||
                control.window == nil || control.currentEditor != text_view ||
                ![text_view.string isEqualToString:original_str] ) {
                return;
            }
            if( completions.empty() ) {
                NSBeep();
                return;
            }
            if( completions.size() == 1 ) {
                [me updateTextView:text_view withAutocompetion:completions.front()];
            }
            else {
                me->m_TextView = text_view;
                me->m_Menu = [me buildMenuWithSuggestions:completions forCurrentPath:current_path];
                [me->m_Menu popUpMenuPositioningItem:nil
                                          atLocation:NSMakePoint(control.frame.origin.x, control.frame.origin.y - 10)
                                              inView:control.superview];
            }
        });
    });
    return true;
}

- (NSMenu *)buildMenuWithSuggestions:(const std::vector<std::string> &)_suggestions
                      forCurrentPath:(const std::string &)_current_path
{
    std::vector<NSString *> directories;
    directories.reserve(_suggestions.size());
    for( const auto &suggestion : _suggestions )
        directories.emplace_back([NSString stringWithUTF8StdString:suggestion]);

    std::ranges::sort(directories, [](auto _1st, auto _2nd) {
        const auto opts = NSCaseInsensitiveSearch | NSNumericSearch | NSWidthInsensitiveSearch | NSForcedOrderingSearch;
        return [_1st compare:_2nd options:opts] < 0;
    });

    const size_t total = directories.size();
    const size_t shown = std::min(total, g_MaxAutoCompletionMenuItems);
    const bool use_custom_icons = self.isNativeVFS && shown <= g_MaxAutoCompletionCustomIcons;
    static const auto icon_size = NSMakeSize(16., 16.);
    NSImage *const generic_folder = [[NSImage imageNamed:NSImageNameFolder] copy];
    generic_folder.size = icon_size;

    NSMenu *menu = [NSMenu new];

    for( size_t idx = 0; idx < shown; ++idx ) {
        NSString *const directory = directories[idx];
        NSMenuItem *it = [NSMenuItem new];
        it.title = directory;
        it.target = self;
        it.action = @selector(menuItemClicked:);
        it.representedObject = directory;

        NSImage *image = nil;
        if( use_custom_icons ) {
            const auto path = m_Completion->Complete(_current_path, directory.UTF8String);
            image = [NSWorkspace.sharedWorkspace iconForFile:[NSString stringWithUTF8StdString:path]];
            image.size = icon_size;
        }
        else {
            image = generic_folder;
        }
        it.image = image;

        [menu addItem:it];
    }

    if( total > shown ) {
        NSMenuItem *const more = [[NSMenuItem alloc]
            initWithTitle:[NSString stringWithFormat:nc::ops::NSLocalizedString(@"… (%zu more)",
                                                                                "Autocomplete overflow indicator"),
                                                     total - shown]
                   action:nil
            keyEquivalent:@""];
        more.enabled = false;
        [menu addItem:more];
    }

    return menu;
}

- (void)menuItemClicked:(id)sender
{
    const auto item = nc::objc_cast<NSMenuItem>(sender);
    if( !item )
        return;

    const auto directory = nc::objc_cast<NSString>(item.representedObject);
    if( !directory )
        return;

    NSTextView *view = m_TextView;
    if( !view )
        return;

    [self updateTextView:view withAutocompetion:directory.fileSystemRepresentationSafe];
}

- (void)updateTextView:(NSTextView *)_text_view withAutocompetion:(const std::string &)_directory_name
{
    const auto current = std::string(_text_view.string.fileSystemRepresentationSafe);
    const auto updated = m_Completion->Complete(current, _directory_name);
    [_text_view setString:[NSString stringWithUTF8StdString:updated]];
    [_text_view didChangeText];
}

@end

namespace nc::ops {

DirectoryPathAutoCompletionImpl::DirectoryPathAutoCompletionImpl(VFSHostPtr _vfs) : m_VFS(std::move(_vfs))
{
    if( m_VFS == nullptr )
        throw std::invalid_argument("DirectoryPathAutoCompletionImpl: no vfs");
}

std::vector<std::string> DirectoryPathAutoCompletionImpl::PossibleCompletions(const std::string &_path)
{
    std::string lookup_path = _path;
    if( m_VFS->IsNativeFS() && !lookup_path.empty() && lookup_path.front() == '~' ) {
        if( lookup_path == "~" )
            lookup_path = "~/";
        if( NSString *const ns = [NSString stringWithUTF8StdString:lookup_path] ) {
            NSString *const expanded = ns.stringByExpandingTildeInPath;
            if( expanded != nil ) {
                const bool had_slash = lookup_path.back() == '/';
                lookup_path = expanded.fileSystemRepresentationSafe;
                if( had_slash )
                    lookup_path = EnsureTrailingSlash(lookup_path);
            }
        }
    }
    const auto directory = ExtractDirectory(lookup_path);
    if( const auto listing = ListingForDir(directory) ) {
        const auto filename = ExtractFilename(lookup_path);
        const auto indices = ListDirsWithPrefix(*listing, filename);

        std::vector<std::string> directories;
        directories.reserve(indices.size());
        for( const auto index : indices )
            directories.emplace_back(listing->Filename(index));

        std::ranges::sort(directories);

        return directories;
    }
    return {};
}

std::string DirectoryPathAutoCompletionImpl::Complete(const std::string &_path, const std::string &_completion)
{
    if( _path == "~" )
        return EnsureTrailingSlash("~/" + _completion);

    std::filesystem::path path = _path;

    if( path.has_filename() )
        path.remove_filename();

    path /= _completion;

    return EnsureTrailingSlash(path.native());
}

std::string DirectoryPathAutoCompletionImpl::ExtractDirectory(const std::string &_path)
{
    const std::filesystem::path path = _path;
    if( path == "/" )
        return path.native();

    if( path.has_filename() )
        return path.parent_path().native();

    return path.native();
}

std::string DirectoryPathAutoCompletionImpl::ExtractFilename(const std::string &_path)
{
    const std::filesystem::path path = _path;

    if( path.has_filename() )
        if( path.native().back() != '/' )
            return path.filename().native();

    return "";
}

VFSListingPtr DirectoryPathAutoCompletionImpl::ListingForDir(const std::string &_path)
{
    if( _path.empty() )
        return nullptr;

    const auto path = EnsureTrailingSlash(_path);

    {
        const std::lock_guard lock{m_ListingLock};
        if( m_LastListing && m_LastListing->Directory() == path )
            return m_LastListing;
    }

    const std::expected<VFSListingPtr, Error> listing = m_VFS->FetchDirectoryListing(path, VFSFlags::F_NoDotDot);
    if( listing ) {
        const std::lock_guard lock{m_ListingLock};
        m_LastListing = *listing;
        return m_LastListing;
    }
    return {};
}

std::vector<unsigned> DirectoryPathAutoCompletionImpl::ListDirsWithPrefix(const VFSListing &_listing,
                                                                          const std::string &_prefix)
{
    std::vector<unsigned> result;

    const auto prefix = [NSString stringWithUTF8StdString:_prefix];
    const auto range = NSMakeRange(0, prefix.length);

    for( const auto &i : _listing ) {

        if( !i.IsDir() )
            continue;

        const auto name = i.DisplayNameNS();

        if( name.length < range.length )
            continue;

        const auto compare = [name compare:prefix options:NSCaseInsensitiveSearch range:range];

        if( compare == NSOrderedSame )
            result.emplace_back(i.Index());
    }

    return result;
}

} // namespace nc::ops
