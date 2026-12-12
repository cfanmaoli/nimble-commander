// Copyright (C) 2016-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ViewerViewController.h"
#include "ViewerFooter.h"
#include "ViewerSearchView.h"
#include <Viewer/Log.h>
#include <Viewer/Localizable.h>
#include <VFS/VFS.h>
#include <CUI/ProcessSheetController.h>
#include <Config/Config.h>
#include <VFS/SearchInFile.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/NativeFSManager.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <Utility/ActionsShortcutsManager.h>
#include "History.h"
#include <Base/SerialQueue.h>
#include <Base/algo.h>
#include "Internal.h"
#include <atomic>

namespace nc::viewer {

static const auto g_ConfigRespectComAppleTextEncoding = "viewer.respectComAppleTextEncoding";
static const auto g_ConfigSearchCaseSensitive = "viewer.searchCaseSensitive";
static const auto g_ConfigSearchForWholePhrase = "viewer.searchForWholePhrase";
static const auto g_ConfigWindowSize = "viewer.fileWindowSize";
static const auto g_ConfigAutomaticRefresh = "viewer.automaticRefresh";
static const auto g_AutomaticRefreshDelay = std::chrono::milliseconds(200);
static constexpr int g_SearchWindowSize = 2 * 1024 * 1024; // 2 MiB search window

static bool IsControllerPathUnderMount(std::string_view _path, std::string_view _mount) noexcept
{
    if( _path.empty() || _mount.empty() )
        return false;
    while( _mount.size() > 1 && _mount.back() == '/' )
        _mount.remove_suffix(1);
    if( _mount == "/" )
        return _path.starts_with('/');
    return _path == _mount ||
           (_path.size() > _mount.size() && _path.starts_with(_mount) && _path[_mount.size()] == '/');
}

static utility::Encoding EncodingFromXAttr(const VFSFilePtr &_f);

// Stateless random-access VFSFile wrapper for native regular files:
// delegates each Open / ReadAt / Close cycle through NativeHost::CreateFile (preserving RoutedIO Admin Mode)
// and closes the underlying descriptor immediately after each window read, so leaving an Internal Viewer
// window open never holds a persistent FD blocking volume eject.
class StatelessNativeReadOnlyFile final : public VFSFile
{
public:
    StatelessNativeReadOnlyFile(std::string_view _path, const VFSHostPtr &_host) : VFSFile(_path, _host) {}

    std::expected<void, Error> Open(unsigned long _open_flags, const VFSCancelChecker &_cancel_checker) override
    {
        if( (_open_flags & VFSFlags::OF_Write) != 0 )
            return std::unexpected(Error{Error::POSIX, EPERM});
        if( !Host() )
            return std::unexpected(Error{Error::POSIX, EINVAL});

        const auto st = Host()->Stat(Path(), 0, _cancel_checker);
        if( !st )
            return std::unexpected(st.error());
        if( st->mode_bits.dir )
            return std::unexpected(Error{Error::POSIX, EISDIR});

        const auto exp_file = Host()->CreateFile(Path(), _cancel_checker);
        if( !exp_file )
            return std::unexpected(exp_file.error());
        const VFSFilePtr &tmp = *exp_file;
        if( const auto rc = tmp->Open(VFSFlags::OF_Read, _cancel_checker); !rc )
            return rc;
        const auto close_tmp = at_scope_end([&] { std::ignore = tmp->Close(); });

        const auto sz = tmp->Size();
        if( !sz )
            return std::unexpected(sz.error());

        m_XAttrEncoding = EncodingFromXAttr(tmp);
        m_Size.store(*sz, std::memory_order_release);
        m_Opened.store(true, std::memory_order_release);
        return {};
    }

    bool IsOpened() const override { return m_Opened.load(std::memory_order_acquire); }

    std::expected<void, Error> Close() override
    {
        m_Opened.store(false, std::memory_order_release);
        return {};
    }

    ReadParadigm GetReadParadigm() const override { return ReadParadigm::Random; }

    std::expected<uint64_t, Error> Size() const override
    {
        if( !IsOpened() || !Host() )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        if( const auto st = Host()->Stat(Path(), 0); st && !st->mode_bits.dir ) {
            m_Size.store(st->size, std::memory_order_release);
            return st->size;
        }
        return m_Size.load(std::memory_order_acquire);
    }

    std::expected<size_t, Error> ReadAt(off_t _pos, void *_buf, size_t _size) override
    {
        if( !IsOpened() || !Host() || _pos < 0 )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        if( _size == 0 )
            return size_t{0};

        const auto exp_file = Host()->CreateFile(Path());
        if( !exp_file )
            return std::unexpected(exp_file.error());
        const VFSFilePtr &tmp = *exp_file;
        if( const auto rc = tmp->Open(VFSFlags::OF_Read); !rc )
            return std::unexpected(rc.error());
        const auto close_tmp = at_scope_end([&] { std::ignore = tmp->Close(); });

        size_t total = 0;
        auto *dst = static_cast<uint8_t *>(_buf);
        while( total < _size ) {
            const auto ret = tmp->ReadAt(_pos + static_cast<off_t>(total), dst + total, _size - total);
            if( !ret )
                return std::unexpected(ret.error());
            if( *ret == 0 )
                break;
            total += *ret;
        }
        return total;
    }

    [[nodiscard]] utility::Encoding DetectedXAttrEncoding() const noexcept { return m_XAttrEncoding; }

private:
    mutable std::atomic_uint64_t m_Size{0};
    std::atomic_bool m_Opened{false};
    utility::Encoding m_XAttrEncoding = utility::Encoding::ENCODING_INVALID;
};

static utility::Encoding EncodingFromXAttr(const VFSFilePtr &_f)
{
    char buf[128];
    const std::expected<size_t, Error> r = _f->XAttrGet("com.apple.TextEncoding", buf, sizeof(buf));
    if( !r || *r >= sizeof(buf) )
        return utility::Encoding::ENCODING_INVALID;
    buf[*r] = 0;
    return utility::FromComAppleTextEncodingXAttr(buf);
}

static int InvertBitFlag(int _value, int _flag)
{
    return (_value & ~_flag) | (~_value & _flag);
}

} // namespace nc::viewer

@interface NCViewerVerticalPostionToStringTransformer : NSValueTransformer
@end
@implementation NCViewerVerticalPostionToStringTransformer
+ (Class)transformedValueClass
{
    return NSString.class;
}
- (id)transformedValue:(id)value
{
    if( auto number = nc::objc_cast<NSNumber>(value) )
        return [NSString stringWithFormat:@"%2.0f%%", 100.0 * number.doubleValue];
    else
        return @"";
}
@end

namespace nc::viewer {

struct BackgroundFileOpener {
    std::expected<void, Error> Open(VFSHostPtr _vfs,
                                    const std::string &_path,
                                    const nc::config::Config &_config,
                                    int _window_size,
                                    std::optional<uint64_t> _initial_center_offset = std::nullopt);

    VFSFilePtr original_file;
    VFSSeqToRandomROWrapperFilePtr seq_wrapper;
    VFSFilePtr work_file;
    std::shared_ptr<nc::vfs::FileWindow> viewer_file_window;
    std::shared_ptr<nc::vfs::FileWindow> search_file_window;
    std::shared_ptr<nc::vfs::SearchInFile> search_in_file;
    utility::Encoding xattr_encoding = utility::Encoding::ENCODING_INVALID;
};

} // namespace nc::viewer

@interface NCViewerViewController ()

@property(nonatomic) IBOutlet NSPopover *goToPositionPopover;
@property(nonatomic) IBOutlet NSTextField *goToPositionValueTextField;
@property(nonatomic) IBOutlet NSPopUpButton *goToPositionKindButton;

@end

@implementation NCViewerViewController {
    std::string m_Path;
    std::string m_GlobalFilePath;
    VFSHostPtr m_VFS;
    VFSFilePtr m_OriginalFile;                   // may be not opened if SeqWrapper is used
    VFSSeqToRandomROWrapperFilePtr m_SeqWrapper; // may be nullptr if underlying VFS supports ReadAt
    VFSFilePtr m_WorkFile;                       // the one actually used
    nc::vfs::FileObservationToken m_FileObservationToken;
    std::atomic_bool m_AutomaticFileRefreshScheduled;
    std::shared_ptr<nc::vfs::FileWindow> m_ViewerFileWindow;
    std::shared_ptr<nc::vfs::FileWindow> m_SearchFileWindow;
    std::shared_ptr<nc::vfs::SearchInFile> m_SearchInFile;
    nc::base::SerialQueue m_SearchInFileQueue;
    nc::viewer::History *m_History;
    nc::config::Config *m_Config;
    const nc::utility::ActionsShortcutsManager *m_Shortcuts;
    nc::utility::Encoding m_DetectedXAttrEncoding;

    // UI
    NCViewerView *m_View;
    NSSearchField *m_SearchField;
    NSProgressIndicator *m_SearchProgressIndicator;
    NSString *m_VerboseTitle;
}

@synthesize view = m_View;
@synthesize verboseTitle = m_VerboseTitle;
@synthesize filePath = m_Path;
@synthesize fileVFS = m_VFS;
@synthesize goToPositionPopover;
@synthesize goToPositionValueTextField;
@synthesize goToPositionKindButton;

- (instancetype)initWithHistory:(nc::viewer::History &)_history
                         config:(nc::config::Config &)_config
                      shortcuts:(const nc::utility::ActionsShortcutsManager &)_shortcuts
{
    using namespace nc::viewer;
    self = [super init];
    if( self ) {
        Log::Debug("created new NCViewerViewController {}", nc::objc_bridge_cast<void>(self));
        m_History = &_history;
        m_Config = &_config;
        m_Shortcuts = &_shortcuts;
        m_DetectedXAttrEncoding = nc::utility::Encoding::ENCODING_INVALID;
        m_AutomaticFileRefreshScheduled = false;
        __weak NCViewerViewController *weak_self = self;
        m_SearchInFileQueue.SetOnChange(
            [=] { [static_cast<NCViewerViewController *>(weak_self) onSearchInFileQueueStateChanged]; });

        NSString *const unmount_notif =
            [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                     length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                                   encoding:NSUTF8StringEncoding];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(volumeWillUnmount:)
                                                   name:unmount_notif
                                                 object:nil];

        NSNib *mynib = [[NSNib alloc] initWithNibNamed:@"InternalViewerController" bundle:Bundle()];
        [mynib instantiateWithOwner:self topLevelObjects:nil];
    }
    return self;
}

- (void)dealloc
{
    using namespace nc::viewer;
    dispatch_assert_main_queue();
    Log::Debug("deallocating NCViewerViewController {}", nc::objc_bridge_cast<void>(self));
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [m_View removeObserver:self forKeyPath:@"verticalPositionPercentage"];
    [m_View.footer removeObserver:self forKeyPath:@"mode"];
    [m_View.footer removeObserver:self forKeyPath:@"encoding"];
    [m_View.footer removeObserver:self forKeyPath:@"wrapLines"];
    [m_View.footer removeObserver:self forKeyPath:@"highlightingLanguage"];
    [self clear];
}

- (void)volumeWillUnmount:(NSNotification *)_notification
{
    dispatch_assert_main_queue();
    NSString *const mount_ns = _notification.userInfo[@"path"];
    if( mount_ns == nil || !m_VFS || !m_VFS->IsNativeFS() )
        return;
    const std::string mount_path = mount_ns.fileSystemRepresentationSafe;
    if( !nc::viewer::IsControllerPathUnderMount(m_Path, mount_path) )
        return;

    m_SearchInFileQueue.Stop();
    m_SearchInFileQueue.Wait();
    m_FileObservationToken.reset();
    [m_View releasePreviewForUnmountingMount:mount_path];
}

- (void)clear
{
    dispatch_assert_main_queue();
    m_SearchInFileQueue.Stop();
    m_SearchInFileQueue.Wait();

    [m_View detachFromFile];
    m_View.searchView.hidden = true;
    m_SearchInFile.reset();
    m_ViewerFileWindow.reset();
    m_SearchFileWindow.reset();
    m_WorkFile.reset();
    m_SeqWrapper.reset();
    m_OriginalFile.reset();
    m_VFS.reset();
    m_Path.clear();
    m_GlobalFilePath.clear();
    m_FileObservationToken.reset();
}

- (void)setFile:(std::string)path at:(VFSHostPtr)vfs
{
    //    dispatch_assert_main_queue();
    // current state checking?

    if( path.empty() || !vfs )
        throw std::logic_error("invalid args for - (void) setFile:(string)path at:(VFSHostPtr)vfs");

    m_Path = path;
    m_VFS = vfs;
}

- (bool)performBackgroundOpening
{
    using namespace nc::viewer;
    dispatch_assert_background_queue();

    std::optional<uint64_t> initial_offset;
    if( m_VFS && m_History && m_History->Enabled() && m_History->Options().position ) {
        const std::string global_guess = VFSFile(m_Path, m_VFS).ComposeVerbosePath();
        if( auto saved = m_History->EntryByPath(global_guess); saved && saved->position > 0 )
            initial_offset = saved->position;
    }

    BackgroundFileOpener opener;
    const std::expected<void, nc::Error> open_err =
        opener.Open(m_VFS, m_Path, *m_Config, self.fileWindowSize, initial_offset);
    if( !open_err )
        return false;
    m_OriginalFile = std::move(opener.original_file);
    m_SeqWrapper = std::move(opener.seq_wrapper);
    m_WorkFile = std::move(opener.work_file);
    m_ViewerFileWindow = std::move(opener.viewer_file_window);
    m_SearchFileWindow = std::move(opener.search_file_window);
    m_SearchInFile = std::move(opener.search_in_file);
    m_DetectedXAttrEncoding = opener.xattr_encoding;
    m_GlobalFilePath = m_WorkFile->ComposeVerbosePath();

    [self buildTitle];

    if( m_Config->GetBool(g_ConfigAutomaticRefresh) ) {
        assert(m_VFS);
        __weak NCViewerViewController *weak_self = self;
        m_FileObservationToken = m_VFS->ObserveFileChanges(m_Path, [weak_self] {
            if( NCViewerViewController *const strong_self = weak_self )
                [strong_self onFileChanged];
        });
    }

    return true;
}

- (void)show
{
    using namespace nc::viewer;
    dispatch_assert_main_queue();
    assert(self.view != nil);

    // try to load a saved info if any
    if( auto info = m_History->EntryByPath(m_GlobalFilePath) ) {
        auto options = m_History->Options();
        if( options.wrapping )
            m_View.wordWrap = info->wrapping;
        const std::optional<std::string> language = options.language ? info->language : std::nullopt;
        if( options.encoding && options.mode ) {
            [m_View setKnownFile:m_ViewerFileWindow encoding:info->encoding mode:info->view_mode language:language];
        }
        else {
            [m_View setFile:m_ViewerFileWindow];
            if( options.encoding )
                m_View.encoding = info->encoding;
            if( options.mode )
                m_View.mode = info->view_mode;
        }
        if( options.position )
            m_View.verticalPositionInBytes = info->position;
        if( options.selection )
            m_View.selectionInFile = info->selection;
        if( language )
            m_View.language = language.value();
    }
    else {
        const nc::utility::Encoding hint = m_Config->GetBool(g_ConfigRespectComAppleTextEncoding)
                                               ? m_DetectedXAttrEncoding
                                               : nc::utility::Encoding::ENCODING_INVALID;
        [m_View setFile:m_ViewerFileWindow encodingHint:hint];
    }

    m_View.hotkeyDelegate = self;
}

- (void)saveFileState
{
    if( !m_History->Enabled() )
        return;

    if( m_GlobalFilePath.empty() ) // are we actually loaded?
        return;

    // do our state persistance stuff
    nc::viewer::History::Entry info;
    info.path = m_GlobalFilePath;
    info.position = m_View.verticalPositionInBytes;
    info.wrapping = m_View.wordWrap;
    info.view_mode = m_View.mode;
    info.encoding = m_View.encoding;
    info.selection = m_View.selectionInFile;
    info.language = m_View.language;
    m_History->AddEntry(std::move(info));
}

- (unsigned)fileWindowSize
{
    using namespace nc::viewer;
    unsigned file_window_size = nc::vfs::FileWindow::DefaultWindowSize;
    unsigned file_window_pow2x = m_Config->GetInt(g_ConfigWindowSize);
    if( file_window_pow2x <= 5 )
        file_window_size *= 1 << file_window_pow2x;
    return file_window_size;
}

- (void)setView:(NCViewerView *)view
{
    if( m_View == view )
        return;

    m_View = view;
    [m_View addObserver:self forKeyPath:@"verticalPositionPercentage" options:0 context:nullptr];
    [m_View.footer addObserver:self forKeyPath:@"mode" options:0 context:nullptr];
    [m_View.footer addObserver:self forKeyPath:@"encoding" options:0 context:nullptr];
    [m_View.footer addObserver:self forKeyPath:@"wrapLines" options:0 context:nullptr];
    [m_View.footer addObserver:self forKeyPath:@"highlightingLanguage" options:0 context:nullptr];
    m_View.footer.filePositionClickTarget = self;
    m_View.footer.filePositionClickAction = @selector(onPositionButtonClicked:);

    [self setSearchField:m_View.searchView.searchField];
    [self setSearchProgressIndicator:m_View.searchView.progressIndicator];
}

- (void)setSearchField:(NSSearchField *)searchField
{
    using namespace nc::viewer;
    if( m_SearchField == searchField )
        return;

    m_SearchField = searchField;
    m_SearchField.target = self;
    m_SearchField.action = @selector(onSearchFieldAction:);
    m_SearchField.delegate = self;
    auto cell = static_cast<NSSearchFieldCell *>(m_SearchField.cell);
    cell.placeholderString = localizable::ViewControllerSearchInFilePlaceholder();
    cell.sendsWholeSearchString = true;
    cell.recentsAutosaveName = @"BigFileViewRecentSearches";
    cell.maximumRecents = 20;
    cell.searchMenuTemplate = self.searchFieldMenu;
}

- (BOOL)control:(NSControl *)control
               textView:(NSTextView *) [[maybe_unused]] _text_view
    doCommandBySelector:(SEL)commandSelector
{
    if( control == m_SearchField && commandSelector == @selector(cancelOperation:) ) {
        [m_View.window makeFirstResponder:m_View.keyboardResponder];
        m_View.searchView.hidden = true;
        return true;
    }
    return false;
}

- (NSMenu *)searchFieldMenu
{
    using namespace nc::viewer;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Search Menu"];
    NSMenuItem *item;

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerCaseSensitiveSearchMenuTitle()
                                      action:@selector(onSearchFieldMenuCaseSensitiveAction:)
                               keyEquivalent:@""];
    item.state = m_Config->GetBool(g_ConfigSearchCaseSensitive);
    item.target = self;
    [menu insertItem:item atIndex:0];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerFindWholePhraseMenuTitle()
                                      action:@selector(onSearchFiledMenuWholePhraseSearch:)
                               keyEquivalent:@""];
    item.state = m_Config->GetBool(g_ConfigSearchForWholePhrase);
    item.target = self;
    [menu insertItem:item atIndex:1];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerClearRecentsMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldClearRecentsMenuItemTag;
    [menu insertItem:item atIndex:2];

    item = [NSMenuItem separatorItem];
    item.tag = NSSearchFieldRecentsTitleMenuItemTag;
    [menu insertItem:item atIndex:3];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerRecentSearchesMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldRecentsTitleMenuItemTag;
    [menu insertItem:item atIndex:4];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerRecentsMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldRecentsMenuItemTag;
    [menu insertItem:item atIndex:5];

    return menu;
}

- (IBAction)onMainMenuPerformFindAction:(id) [[maybe_unused]] _sender
{
    self.view.searchView.hidden = false;
    [self.view.window makeFirstResponder:m_SearchField];
}

- (IBAction)onMainMenuPerformFindNextAction:(id) [[maybe_unused]] _sender
{
    self.view.searchView.hidden = false;
    [self onSearchFieldAction:self];
}

- (void)onSearchFieldAction:(id) [[maybe_unused]] _sender
{
    if( !m_SearchInFile )
        return;

    NSString *str = m_SearchField.stringValue;
    if( str.length == 0 ) {
        m_SearchInFileQueue.Stop(); // we should stop current search if any
        m_SearchInFileQueue.Wait();
        m_View.selectionInFile = CFRangeMake(-1, 0);
        return;
    }

    // Stop any running background search BEFORE inspecting or mutating m_SearchInFile.
    const bool had_running_search = !m_SearchInFileQueue.Empty();
    if( had_running_search ) {
        m_SearchInFileQueue.Stop();
        m_SearchInFileQueue.Wait();
    }

    const bool query_changed = m_SearchInFile->TextSearchString() == nullptr ||
                               [str compare:(__bridge NSString *)m_SearchInFile->TextSearchString()] != NSOrderedSame ||
                               m_SearchInFile->TextSearchEncoding() != m_View.encoding;

    if( query_changed ) {
        // user did some changes in search request
        m_View.selectionInFile = CFRangeMake(-1, 0); // remove current selection

        const uint64_t view_offset = m_View.verticalPositionInBytes;
        const nc::utility::Encoding encoding = m_View.encoding;
        const uint64_t file_size = m_SearchFileWindow ? m_SearchFileWindow->FileSize() : 0;
        const uint64_t clamped_offset = (file_size > 0 && view_offset < file_size) ? view_offset : 0;
        m_SearchInFile->MoveCurrentPosition(clamped_offset);
        m_SearchInFile->ToggleTextSearch((__bridge CFStringRef)str, encoding);
    }
    else if( had_running_search ) {
        // User hit Enter again while identical search was already in flight; resume from current position.
    }

    const auto search_ptr = m_SearchInFile;
    __weak NCViewerViewController *const weak_self = self;
    m_SearchInFileQueue.Run([weak_self, search_ptr] {
        NCViewerViewController *const strong_self = weak_self;
        if( !strong_self || !search_ptr )
            return;

        if( search_ptr->IsEOF() )
            search_ptr->MoveCurrentPosition(0);

        const auto result = search_ptr->Search([weak_self] {
            NCViewerViewController *const me = weak_self;
            return me == nil || me->m_SearchInFileQueue.IsStopped();
        });

        if( result.response == nc::vfs::SearchInFile::Response::Found ) {
            const auto range = CFRangeMake(result.location->offset, result.location->bytes_len);
            dispatch_to_main_queue([weak_self, range] {
                if( NCViewerViewController *const main_self = weak_self ) {
                    main_self->m_View.selectionInFile = range;
                    [main_self->m_View scrollToSelection];
                }
            });
        }
    });
}

- (void)onSearchInFileQueueStateChanged
{
    if( m_SearchInFileQueue.Empty() )
        dispatch_to_main_queue([=] { [m_SearchProgressIndicator stopAnimation:self]; });
    else
        dispatch_to_main_queue_after(std::chrono::milliseconds{100},
                                     [=] { // should be 100 ms of workload before user will get spinning indicator
                                         if( !m_SearchInFileQueue.Empty() ) // need to check if task was already done
                                             [m_SearchProgressIndicator startAnimation:self];
                                     });
}

- (void)onSearchFieldMenuCaseSensitiveAction:(id) [[maybe_unused]] _sender
{
    using namespace nc::viewer;
    using nc::vfs::SearchInFile;
    using Options = SearchInFile::Options;
    if( !m_SearchInFile )
        return;
    m_SearchInFileQueue.Stop();
    m_SearchInFileQueue.Wait();

    const auto options = static_cast<Options>(
        InvertBitFlag(static_cast<int>(m_SearchInFile->SearchOptions()), static_cast<int>(Options::CaseSensitive)));
    m_SearchInFile->SetSearchOptions(options);

    auto cell = static_cast<NSSearchFieldCell *>(m_SearchField.cell);
    NSMenu *menu = cell.searchMenuTemplate;
    [menu itemAtIndex:0].state = (options & Options::CaseSensitive) != Options::None;
    cell.searchMenuTemplate = menu;
    m_Config->Set(g_ConfigSearchCaseSensitive, bool(options & Options::CaseSensitive));
}

- (void)onSearchFiledMenuWholePhraseSearch:(id) [[maybe_unused]] _sender
{
    using namespace nc::viewer;
    using nc::vfs::SearchInFile;
    using Options = SearchInFile::Options;
    if( !m_SearchInFile )
        return;
    m_SearchInFileQueue.Stop();
    m_SearchInFileQueue.Wait();

    const auto options = static_cast<Options>(
        InvertBitFlag(static_cast<int>(m_SearchInFile->SearchOptions()), static_cast<int>(Options::FindWholePhrase)));
    m_SearchInFile->SetSearchOptions(options);

    auto cell = static_cast<NSSearchFieldCell *>(m_SearchField.cell);
    NSMenu *menu = cell.searchMenuTemplate;
    [menu itemAtIndex:1].state = (options & Options::FindWholePhrase) != Options::None;
    cell.searchMenuTemplate = menu;
    m_Config->Set(g_ConfigSearchForWholePhrase, bool(options & Options::FindWholePhrase));
}

- (void)setSearchProgressIndicator:(NSProgressIndicator *)searchProgressIndicator
{
    dispatch_assert_main_queue();
    if( m_SearchProgressIndicator == searchProgressIndicator )
        return;

    m_SearchProgressIndicator = searchProgressIndicator;
}

- (void)onPositionButtonClicked:(id)_sender
{
    [self.goToPositionPopover showRelativeToRect:nc::objc_cast<NSView>(_sender).bounds
                                          ofView:nc::objc_cast<NSView>(_sender)
                                   preferredEdge:/*NSMaxYEdge*/ NSMinYEdge];
}

- (void)popoverWillShow:(NSNotification *) [[maybe_unused]] _notification
{
    [self.goToPositionValueTextField.window setInitialFirstResponder:self.goToPositionValueTextField];
    [self.goToPositionValueTextField.window makeFirstResponder:self.goToPositionValueTextField];
}

- (IBAction)onGoToPositionActionClicked:(id) [[maybe_unused]] _sender
{
    [self.goToPositionPopover close];
    const auto string = [self.goToPositionValueTextField stringValue];
    if( self.goToPositionKindButton.selectedTag == 0 ) {
        const double pos = string.doubleValue / 100.;
        [m_View scrollToVerticalPosition:std::clamp(pos, 0., 1.)];
    }
    if( self.goToPositionKindButton.selectedTag == 1 ) {
        const unsigned long long pos = string.integerValue;
        m_View.verticalPositionInBytes = std::clamp(pos, 0ull, m_WorkFile->Size().value_or(0ull));
    }
}

- (void)buildTitle
{
    using namespace nc::viewer;
    NSString *path = [NSString stringWithUTF8StdString:m_GlobalFilePath];
    if( path == nil )
        path = @"...";
    NSString *title = [NSString stringWithFormat:localizable::ViewControllerTitleFormat(), path];

    [self willChangeValueForKey:@"verboseTitle"];
    m_VerboseTitle = title;
    [self didChangeValueForKey:@"verboseTitle"];
}

- (void)markSelection:(CFRange)_selection forSearchTerm:(std::string)_request
{
    dispatch_assert_main_queue();

    m_SearchInFileQueue.Stop(); // we should stop current search if any
    m_SearchInFileQueue.Wait();

    self.view.selectionInFile = _selection;
    [self.view scrollToSelection];

    NSString *search_request = [NSString stringWithUTF8StdString:_request];
    m_SearchField.stringValue = search_request ?: @"";

    if( !m_SearchInFile || !m_SearchFileWindow )
        return;

    const int64_t next_pos = _selection.location + _selection.length;
    if( next_pos >= 0 && next_pos < static_cast<int64_t>(m_SearchFileWindow->FileSize()) )
        m_SearchInFile->MoveCurrentPosition(static_cast<uint64_t>(next_pos));
    else
        m_SearchInFile->MoveCurrentPosition(0);
    if( search_request != nil )
        m_SearchInFile->ToggleTextSearch((__bridge CFStringRef)search_request, m_View.encoding);
}

- (bool)isOpened
{
    return m_WorkFile != nullptr;
}

- (void)commitRefresh:(nc::viewer::BackgroundFileOpener &)_opener
{
    dispatch_assert_main_queue();

    m_SearchInFileQueue.Stop();
    m_SearchInFileQueue.Wait();

    if( m_SearchInFile && _opener.search_in_file ) {
        _opener.search_in_file->SetSearchOptions(m_SearchInFile->SearchOptions());
        if( m_SearchInFile->TextSearchString() != nullptr ) {
            _opener.search_in_file->ToggleTextSearch(m_SearchInFile->TextSearchString(),
                                                     m_SearchInFile->TextSearchEncoding());
        }
    }

    [m_View replaceFile:_opener.viewer_file_window];

    m_OriginalFile = std::move(_opener.original_file);
    m_SeqWrapper = std::move(_opener.seq_wrapper);
    m_WorkFile = std::move(_opener.work_file);
    m_ViewerFileWindow = std::move(_opener.viewer_file_window);
    m_SearchFileWindow = std::move(_opener.search_file_window);
    m_SearchInFile = std::move(_opener.search_in_file);
    m_DetectedXAttrEncoding = _opener.xattr_encoding;
}

- (void)onRefresh
{
    using namespace nc::viewer;
    Log::Debug("refresh called");
    const uint64_t current_pos = m_View ? m_View.verticalPositionInBytes : 0;
    const bool stick_to_bottom = m_Config->GetBool("viewer.stickToBottomOnRefresh") && m_View != nil;
    std::optional<uint64_t> center_hint;
    if( stick_to_bottom )
        center_hint = std::numeric_limits<uint64_t>::max();
    else if( current_pos > 0 )
        center_hint = current_pos;
    const VFSHostPtr vfs = m_VFS;
    const std::string path = m_Path;
    const int win_sz = self.fileWindowSize;

    __weak NCViewerViewController *weak_self = self;
    dispatch_to_background([weak_self, vfs, path, win_sz, center_hint] {
        NCViewerViewController *const strong_self = weak_self;
        if( !strong_self || !vfs || path.empty() )
            return;

        auto opener = std::make_unique<BackgroundFileOpener>();
        const std::expected<void, nc::Error> open_rc =
            opener->Open(vfs, path, *strong_self->m_Config, win_sz, center_hint);
        if( !open_rc ) {
            Log::Warn("failed to open a path {}, vfs_error: {}", strong_self->m_Path, open_rc.error());
            return;
        }

        dispatch_to_main_queue([weak_self, opener = std::move(opener)] {
            NCViewerViewController *const strong_self = weak_self;
            if( !strong_self )
                return;
            [strong_self commitRefresh:*opener];
        });
    });
}

- (void)onFileChanged
{
    using namespace nc::viewer;
    if( m_AutomaticFileRefreshScheduled )
        return;
    m_AutomaticFileRefreshScheduled = true;
    __weak NCViewerViewController *weak_self = self;
    dispatch_to_main_queue_after(g_AutomaticRefreshDelay, [weak_self] {
        if( NCViewerViewController *const strong_self = weak_self ) {
            strong_self->m_AutomaticFileRefreshScheduled = false;
            [strong_self onRefresh];
        }
    });
}

- (BOOL)performKeyEquivalent:(NSEvent *)_event
{
    using namespace nc::viewer;
    struct Tags {
        int toggle_text;
        int toggle_hex;
        int toggle_preview;
        int show_goto;
        int refresh;
    };
    static const Tags tags = [&] {
        Tags t;
        t.toggle_text = m_Shortcuts->TagFromAction("viewer.toggle_text").value();
        t.toggle_hex = m_Shortcuts->TagFromAction("viewer.toggle_hex").value();
        t.toggle_preview = m_Shortcuts->TagFromAction("viewer.toggle_preview").value();
        t.show_goto = m_Shortcuts->TagFromAction("viewer.show_goto").value();
        t.refresh = m_Shortcuts->TagFromAction("viewer.refresh").value();
        return t;
    }();

    const auto event_shortcut = nc::utility::ActionShortcut(nc::utility::ActionShortcut::EventData(_event));
    const std::optional<int> event_action_tag = m_Shortcuts->FirstOfActionTagsFromShortcut(
        {reinterpret_cast<const int *>(&tags), sizeof(tags) / sizeof(int)}, event_shortcut, "viewer.");

    if( event_action_tag == tags.toggle_text ) {
        [m_View setMode:ViewMode::Text];
        return true;
    }
    if( event_action_tag == tags.toggle_hex ) {
        [m_View setMode:ViewMode::Hex];
        return true;
    }
    if( event_action_tag == tags.toggle_preview ) {
        [m_View setMode:ViewMode::Preview];
        return true;
    }
    if( event_action_tag == tags.show_goto ) {
        [m_View.footer performFilePositionClick:self];
        return true;
    }
    if( event_action_tag == tags.refresh ) {
        [self onRefresh];
        return true;
    }
    return false;
}

- (void)observeValueForKeyPath:(NSString *)_key_path
                      ofObject:(id)_object
                        change:(NSDictionary *) [[maybe_unused]] _change
                       context:(void *) [[maybe_unused]] _context
{
    dispatch_assert_main_queue();
    if( _object == m_View.footer ) {
        if( [_key_path isEqualToString:@"mode"] ) {
            m_View.mode = m_View.footer.mode;
        }
        if( [_key_path isEqualToString:@"encoding"] ) {
            m_View.encoding = m_View.footer.encoding;
        }
        if( [_key_path isEqualToString:@"wrapLines"] ) {
            m_View.wordWrap = m_View.footer.wrapLines;
        }
        if( [_key_path isEqualToString:@"highlightingLanguage"] ) {
            m_View.language = m_View.footer.highlightingLanguage;
        }
    }
    else if( _object == m_View ) {
        if( [_key_path isEqualToString:@"verticalPositionPercentage"] ) {
            m_View.footer.filePosition =
                [NSString stringWithFormat:@"%2.0f%%", 100.0 * m_View.verticalPositionPercentage];
        }
    }
}

@end

namespace nc::viewer {

std::expected<void, Error> BackgroundFileOpener::Open(VFSHostPtr _vfs,
                                                      const std::string &_path,
                                                      const nc::config::Config &_config,
                                                      int _window_size,
                                                      std::optional<uint64_t> _initial_center_offset)
{
    using namespace nc::viewer;
    dispatch_assert_background_queue();
    assert(_vfs);

    if( _vfs->IsNativeFS() ) {
        auto stateless = std::make_shared<StatelessNativeReadOnlyFile>(_path, _vfs);
        if( const std::expected<void, Error> open_err = stateless->Open(VFSFlags::OF_Read, {}); !open_err )
            return open_err;
        xattr_encoding = stateless->DetectedXAttrEncoding();
        original_file = stateless;
        work_file = stateless;
    }
    else {
        if( const std::expected<std::shared_ptr<VFSFile>, Error> exp = _vfs->CreateFile(_path); exp )
            original_file = *exp;
        else
            return std::unexpected(exp.error());

        if( original_file->GetReadParadigm() < VFSFile::ReadParadigm::Random ) {
            // we need to read a file into temporary mem/file storage to access it randomly
            ProcessSheetController *const proc = [ProcessSheetController new];
            proc.title = localizable::ViewControllerOpeningFileTitle();
            [proc Show];

            const auto wrapper = std::make_shared<VFSSeqToRandomROWrapperFile>(original_file);
            const std::expected<void, Error> open_rc = wrapper->Open(
                VFSFlags::OF_Read,
                [=] { return proc.userCancelled; },
                [=](uint64_t _bytes, uint64_t _total) {
                    if( _total > 0 )
                        proc.progress = double(_bytes) / double(_total);
                });
            [proc Close];
            if( !open_rc )
                return open_rc;

            seq_wrapper = wrapper;
            work_file = wrapper;
        }
        else { // just open input file
            if( const std::expected<void, Error> open_err = original_file->Open(VFSFlags::OF_Read); !open_err )
                return open_err;
            xattr_encoding = EncodingFromXAttr(original_file);
            work_file = original_file;
        }
    }

    viewer_file_window = std::make_shared<nc::vfs::FileWindow>();
    if( const std::expected<void, Error> res = viewer_file_window->Attach(work_file, _window_size); !res )
        return std::unexpected(res.error());

    // Pre-position the viewer window on the background thread when restoring saved position or sticking to bottom,
    // avoiding a redundant synchronous main-thread MoveWindow + layout rebuild during -show / -replaceFile:.
    if( _initial_center_offset && viewer_file_window->FileSize() > viewer_file_window->WindowSize() ) {
        const uint64_t max_win_pos = viewer_file_window->FileSize() - viewer_file_window->WindowSize();
        uint64_t desired_pos = 0;
        if( *_initial_center_offset == std::numeric_limits<uint64_t>::max() ||
            *_initial_center_offset >= viewer_file_window->FileSize() ) {
            desired_pos = max_win_pos;
        }
        else {
            const uint64_t half_win = viewer_file_window->WindowSize() / 2;
            desired_pos =
                (*_initial_center_offset > half_win) ? std::min(*_initial_center_offset - half_win, max_win_pos) : 0;
        }
        if( desired_pos > 0 )
            std::ignore = viewer_file_window->MoveWindow(desired_pos);
    }

    const VFSFilePtr search_target = seq_wrapper ? static_cast<VFSFilePtr>(seq_wrapper->Share()) : work_file;
    search_file_window = std::make_shared<nc::vfs::FileWindow>();
    if( const std::expected<void, Error> res = search_file_window->Attach(search_target, g_SearchWindowSize); !res )
        return std::unexpected(res.error());

    using nc::vfs::SearchInFile;
    search_in_file = std::make_shared<SearchInFile>(*search_file_window);

    const auto search_options = [&] {
        using Options = SearchInFile::Options;
        auto opts = Options::None;
        if( _config.GetBool(g_ConfigSearchCaseSensitive) )
            opts |= Options::CaseSensitive;
        if( _config.GetBool(g_ConfigSearchForWholePhrase) )
            opts |= Options::FindWholePhrase;
        return opts;
    }();
    search_in_file->SetSearchOptions(search_options);

    return {};
}

} // namespace nc::viewer
