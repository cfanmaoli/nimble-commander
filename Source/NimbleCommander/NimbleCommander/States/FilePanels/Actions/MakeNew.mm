// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "MakeNew.h"
#include <NimbleCommander/Core/Alert.h>
#include "../PanelController.h"
#include "../MainWindowFilePanelState.h"
#include "../PanelAux.h"
#include <Panel/PanelData.h>
#include "../PanelView.h"
#include "../../MainWindowController.h"
#include <Operations/DirectoryCreation.h>
#include <Operations/DirectoryCreationDialog.h>
#include <Operations/Copying.h>
#include <Utility/StringExtras.h>
#include <ankerl/unordered_dense.h>
#include <Base/dispatch_cpp.h>

namespace nc::panel::actions {

using namespace std::literals;

[[clang::no_destroy]] static const auto g_InitialFileName = []() -> std::string {
    NSString *const stub = NSLocalizedString(@"untitled.txt", "Name for freshly created file by hotkey");
    if( stub && stub.length )
        return stub.fileSystemRepresentationSafe;

    return "untitled.txt";
}();

[[clang::no_destroy]] static const auto g_InitialFolderName = []() -> std::string {
    NSString *const stub = NSLocalizedString(@"untitled folder", "Name for freshly create folder by hotkey");
    if( stub && stub.length )
        return stub.fileSystemRepresentationSafe;

    return "untitled folder";
}();

[[clang::no_destroy]] static const auto g_InitialFolderWithItemsName = []() -> std::string {
    NSString *const stub =
        NSLocalizedString(@"New Folder with Items", "Name for freshly created folder by hotkey with items");
    if( stub && stub.length )
        return stub.fileSystemRepresentationSafe;

    return "New Folder with Items";
}();

static std::string NextName(const std::string &_initial, int _index)
{
    std::filesystem::path p = _initial;
    if( p.has_extension() ) {
        const auto ext = p.extension();
        p.replace_extension();
        return p.native() + " " + std::to_string(_index) + ext.native();
    }
    else
        return p.native() + " " + std::to_string(_index);
}

static std::string AsciiLowerIfAscii(std::string_view _sv, bool &_out_is_ascii)
{
    _out_is_ascii = true;
    std::string out(_sv);
    for( char &ch : out ) {
        if( static_cast<unsigned char>(ch) >= 0x80 ) {
            _out_is_ascii = false;
            return out;
        }
        if( ch >= 'A' && ch <= 'Z' )
            ch = static_cast<char>(ch + ('a' - 'A'));
    }
    return out;
}

static std::string FindSuitableName(const std::string &_initial, const VFSListing &_listing, bool _case_sensitive)
{
    // Single O(N) pass collecting existing names into a hash set instead of up to 100*N scans.
    const unsigned size = _listing.Count();
    if( _case_sensitive ) {
        ankerl::unordered_dense::set<std::string_view> existing;
        existing.reserve(size);
        for( unsigned i = 0; i != size; ++i )
            existing.emplace(_listing.Filename(i));
        auto name = _initial;
        if( !existing.contains(name) )
            return name;
        for( int i = 2; i < 100; ++i ) {
            name = NextName(_initial, i);
            if( !existing.contains(name) )
                return name;
        }
        return "";
    }

    ankerl::unordered_dense::set<std::string> existing_folded;
    existing_folded.reserve(size);
    bool init_ascii = false;
    const std::string init_folded = AsciiLowerIfAscii(_initial, init_ascii);
    for( unsigned i = 0; i != size; ++i ) {
        const std::string_view fn = _listing.Filename(i);
        bool entry_ascii = false;
        std::string folded = AsciiLowerIfAscii(fn, entry_ascii);
        if( entry_ascii ) {
            existing_folded.emplace(std::move(folded));
        }
        else if( NSString *const ns = _listing.FilenameNS(i) ) {
            if( const char *const utf8 = ns.precomposedStringWithCanonicalMapping.lowercaseString.UTF8String )
                existing_folded.emplace(utf8);
        }
    }

    auto fold_candidate = [](const std::string &_candidate) -> std::string {
        bool is_ascii = false;
        std::string folded = AsciiLowerIfAscii(_candidate, is_ascii);
        if( is_ascii )
            return folded;
        NSString *const ns = [NSString stringWithUTF8StdString:_candidate];
        if( const char *const utf8 = ns.precomposedStringWithCanonicalMapping.lowercaseString.UTF8String )
            return utf8;
        return _candidate;
    };

    if( !existing_folded.contains(init_ascii ? init_folded : fold_candidate(_initial)) )
        return _initial;
    for( int i = 2; i < 100; ++i ) {
        auto candidate = NextName(_initial, i);
        if( !existing_folded.contains(fold_candidate(candidate)) )
            return candidate;
    }
    return "";
}

static void ScheduleRenaming(const std::string &_filename, PanelController *_panel)
{
    __weak PanelController *weak_panel = _panel;
    DelayedFocusing req;
    req.filename = _filename;
    req.timeout = 2s;
    req.done = [=] {
        [static_cast<PanelController *>(weak_panel).view discardFieldEditor];
        [static_cast<PanelController *>(weak_panel).view startFieldEditorRenaming];
    };
    [_panel scheduleDelayedFocusing:req];
}

static void ScheduleFocus(const std::string &_filename, PanelController *_panel)
{
    DelayedFocusing req;
    req.filename = _filename;
    req.timeout = 2s;
    [_panel scheduleDelayedFocusing:req];
}

bool MakeNewFile::Predicate(PanelController *_target) const
{
    return _target.isUniform && _target.vfs->IsWritable();
}

void MakeNewFile::Perform(PanelController *_target, id /*_sender*/) const
{
    const std::filesystem::path dir = _target.currentDirectoryPath;
    const VFSHostPtr vfs = _target.vfs;
    const VFSListingPtr listing = _target.data.ListingPtr();
    __weak PanelController *weak_panel = _target;

    dispatch_to_background([=] {
        const bool case_sensitive = vfs->IsCaseSensitiveAtPath(dir.c_str());
        const auto name = FindSuitableName(g_InitialFileName, *listing, case_sensitive);
        if( name.empty() )
            return;

        const std::expected<void, Error> ret = vfs::easy::VFSEasyCreateEmptyFile((dir / name).c_str(), vfs);
        if( !ret ) {
            dispatch_to_main_queue([=] {
                NCAlert *const alert = [[NCAlert alloc] init];
                alert.messageText = NSLocalizedString(@"Failed to create an empty file:",
                                                      "Showing error when trying to create an empty file");
                alert.informativeText = [NSString stringWithUTF8StdString:ret.error().LocalizedFailureReason()];
                [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
                [alert runModal];
            });
            return;
        }

        dispatch_to_main_queue([=] {
            if( PanelController *const panel = weak_panel ) {
                [panel hintAboutFilesystemChange];
                ScheduleRenaming(name, panel);
            }
        });
    });
}

bool MakeNewFolder::Predicate(PanelController *_target) const
{
    return _target.isUniform && _target.vfs->IsWritable();
}

void MakeNewFolder::Perform(PanelController *_target, id /*_sender*/) const
{
    const std::filesystem::path dir = _target.currentDirectoryPath;
    const VFSHostPtr vfs = _target.vfs;
    const VFSListingPtr listing = _target.data.ListingPtr();
    __weak PanelController *weak_panel = _target;

    dispatch_to_background([dir, vfs, listing, weak_panel] {
        const bool case_sensitive = vfs->IsCaseSensitiveAtPath(dir.c_str());
        const auto name = FindSuitableName(g_InitialFolderName, *listing, case_sensitive);
        if( name.empty() )
            return;

        dispatch_to_main_queue([dir, vfs, name, weak_panel] {
            PanelController *const target = weak_panel;
            if( target == nil )
                return;
            const auto op = std::make_shared<nc::ops::DirectoryCreation>(name, dir.native(), *vfs);
            op->ObserveUnticketed(nc::ops::Operation::NotifyAboutCompletion, [weak_panel, name] {
                dispatch_to_main_queue([weak_panel, name] {
                    if( PanelController *const panel = weak_panel ) {
                        [panel hintAboutFilesystemChange];
                        ScheduleRenaming(name, panel);
                    }
                });
            });
            [target.mainWindowController enqueueOperation:op];
        });
    });
}

bool MakeNewFolderWithSelection::Predicate(PanelController *_target) const
{
    const auto item = _target.view.item;
    return _target.isUniform && _target.vfs->IsWritable() && item &&
           (!item.IsDotDot() || _target.data.Stats().selected_entries_amount > 0);
}

void MakeNewFolderWithSelection::Perform(PanelController *_target, id /*_sender*/) const
{
    const std::filesystem::path dir = _target.currentDirectoryPath;
    const VFSHostPtr vfs = _target.vfs;
    const VFSListingPtr listing = _target.data.ListingPtr();
    __weak PanelController *weak_panel = _target;
    const auto files = _target.selectedEntriesOrFocusedEntry;

    if( files.empty() )
        return;

    dispatch_to_background([dir, vfs, listing, weak_panel, files] {
        const bool case_sensitive = vfs->IsCaseSensitiveAtPath(dir.c_str());
        const auto name = FindSuitableName(g_InitialFolderWithItemsName, *listing, case_sensitive);
        if( name.empty() )
            return;

        dispatch_to_main_queue([dir, vfs, name, files, weak_panel] {
            PanelController *const target = weak_panel;
            if( target == nil )
                return;
            const std::filesystem::path destination = (dir / name).concat("/");
            const auto options = MakeDefaultFileMoveOptions();
            const auto op = std::make_shared<nc::ops::Copying>(files, destination.native(), vfs, options);
            op->ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [weak_panel, name] {
                dispatch_to_main_queue([weak_panel, name] {
                    if( PanelController *const panel = weak_panel ) {
                        [panel hintAboutFilesystemChange];
                        ScheduleRenaming(name, panel);
                    }
                });
            });
            [target.mainWindowController enqueueOperation:op];
        });
    });
}

bool MakeNewNamedFolder::Predicate(PanelController *_target) const
{
    return _target.isUniform && _target.vfs->IsWritable();
}

static bool ValidateDirectoryInput(const std::string &_text)
{
    const auto max_len = 256;
    if( _text.empty() || _text.length() > max_len )
        return false;
    static const auto invalid_chars = ":\\\r\t\n";
    return _text.find_first_of(invalid_chars) == std::string::npos;
}

void MakeNewNamedFolder::Perform(PanelController *_target, id /*_sender*/) const
{
    const auto cd = [[NCOpsDirectoryCreationDialog alloc] init];
    if( const auto item = _target.view.item )
        if( !item.IsDotDot() )
            cd.suggestion = std::string{item.Filename()};

    cd.validationCallback = ValidateDirectoryInput;

    const auto handler = ^(NSModalResponse returnCode) {
      if( returnCode == NSModalResponseOK && !cd.result.empty() ) {
          const std::string name = cd.result;
          const std::string dir = _target.currentDirectoryPath;
          const auto vfs = _target.vfs;
          __weak PanelController *weak_panel = _target;

          const auto op = std::make_shared<nc::ops::DirectoryCreation>(name, dir, *vfs);
          const auto weak_op = std::weak_ptr<nc::ops::DirectoryCreation>{op};
          op->ObserveUnticketed(nc::ops::Operation::NotifyAboutCompletion, [=] {
              const auto &dir_names = weak_op.lock()->DirectoryNames();
              const std::string to_focus = dir_names.empty() ? ""s : dir_names.front();
              dispatch_to_main_queue([=] {
                  if( PanelController *const panel = weak_panel ) {
                      [panel hintAboutFilesystemChange];
                      ScheduleFocus(to_focus, panel);
                  }
              });
          });

          [_target.mainWindowController enqueueOperation:op];
      }
    };
    [_target.mainWindowController beginSheet:cd.window completionHandler:handler];
}

static PanelController *FindOppositeController(PanelController *_source)
{
    const auto state = _source.state;
    if( !state.bothPanelsAreVisible )
        return nil;
    if( [state isLeftController:_source] )
        return state.rightPanelController;
    if( [state isRightController:_source] )
        return state.leftPanelController;
    return nil;
}

bool MakeNewNamedFolderInOppositePanel::Predicate(PanelController *_target) const
{
    PanelController *const opposite = FindOppositeController(_target);
    if( !opposite )
        return false;
    return opposite.isUniform && opposite.vfs->IsWritable();
}

void MakeNewNamedFolderInOppositePanel::Perform(PanelController *_target, id /*_sender*/) const
{
    PanelController *const opposite = FindOppositeController(_target);
    if( !opposite || !opposite.isUniform || !opposite.vfs->IsWritable() )
        return;

    const auto cd = [[NCOpsDirectoryCreationDialog alloc] init];
    if( const auto item = _target.view.item )
        if( !item.IsDotDot() )
            cd.suggestion = std::string{item.Filename()};

    cd.validationCallback = ValidateDirectoryInput;

    const auto handler = ^(NSModalResponse returnCode) {
      if( returnCode == NSModalResponseOK && !cd.result.empty() ) {
          const std::string name = cd.result;
          const std::string dir = opposite.currentDirectoryPath;
          const auto vfs = opposite.vfs;
          __weak PanelController *weak_opposite = opposite;

          const auto op = std::make_shared<nc::ops::DirectoryCreation>(name, dir, *vfs);
          const auto weak_op = std::weak_ptr<nc::ops::DirectoryCreation>{op};
          op->ObserveUnticketed(nc::ops::Operation::NotifyAboutCompletion, [=] {
              const auto &dir_names = weak_op.lock()->DirectoryNames();
              const std::string to_focus = dir_names.empty() ? ""s : dir_names.front();
              dispatch_to_main_queue([=] {
                  if( PanelController *const panel = weak_opposite ) {
                      [panel hintAboutFilesystemChange];
                      ScheduleFocus(to_focus, panel);
                  }
              });
          });

          [_target.mainWindowController enqueueOperation:op];
      }
    };
    [_target.mainWindowController beginSheet:cd.window completionHandler:handler];
}

} // namespace nc::panel::actions
