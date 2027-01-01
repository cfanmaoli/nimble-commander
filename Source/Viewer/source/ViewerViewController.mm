// Copyright (C) 2016-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ViewerViewController.h"
#include "PreviewModeView.h"
#include "ViewerFooter.h"
#include "ViewerSearchView.h"
#include <Viewer/BufferSearch.h>
#include <Viewer/FileTypeMode.h>
#include <Viewer/Log.h>
#include <Viewer/Localizable.h>
#include <VFS/ArchiveInspection.h>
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
#include <Base/dispatch_cpp.h>
#include "Internal.h"
#include <algorithm>
#include <atomic>
#include <fcntl.h>
#include <functional>
#include <limits>
#include <mutex>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>
#include <utility>

namespace nc::viewer {

static const auto g_ConfigRespectComAppleTextEncoding = "viewer.respectComAppleTextEncoding";
static const auto g_ConfigSearchCaseSensitive = "viewer.searchCaseSensitive";
static const auto g_ConfigSearchForWholePhrase = "viewer.searchForWholePhrase";
static const auto g_ConfigSearchRegex = "viewer.searchRegex";
static const auto g_ConfigWindowSize = "viewer.fileWindowSize";
static const auto g_ConfigAutomaticRefresh = "viewer.automaticRefresh";
static const auto g_AutomaticRefreshDelay = std::chrono::milliseconds(200);
static constexpr int g_SearchWindowSize = 2 * 1024 * 1024;                     // 2 MiB search window
static constexpr uint64_t g_IncrementalSearchMaxFileSize = 2ULL * 1024 * 1024; // 2 MiB incremental threshold
static constexpr auto g_IncrementalSearchDebounce = std::chrono::milliseconds(120);
static constexpr size_t g_ArchiveFilterDebounceThreshold = 1000;

struct SearchWorkerState {
    std::shared_ptr<nc::vfs::FileWindow> search_win;
    std::shared_ptr<nc::vfs::SearchInFile> search_ptr;
};

static utility::Encoding EncodingFromXAttr(const VFSFilePtr &_f);

struct NativeReadAheadRange {
    uint64_t offset = 0;
    uint64_t count = 0;
};

static constexpr uint64_t kNoReadOffset = std::numeric_limits<uint64_t>::max();
static constexpr uint64_t kMaxNativeReadAheadBytes = 2ULL * 1024ULL * 1024ULL;

static std::optional<NativeReadAheadRange> NativeViewerReadAheadRange(const uint64_t _offset,
                                                                      const uint64_t _total,
                                                                      const uint64_t _file_size,
                                                                      const bool _is_backward) noexcept
{
    if( _total == 0 || _file_size == 0 )
        return std::nullopt;

    const uint64_t advise_cap = std::min<uint64_t>(_total, kMaxNativeReadAheadBytes);
    if( _is_backward ) {
        const uint64_t end = std::min<uint64_t>(_offset, _file_size);
        if( end == 0 )
            return std::nullopt;
        const uint64_t count = std::min<uint64_t>(end, advise_cap);
        return NativeReadAheadRange{.offset = end - count, .count = count};
    }

    if( _offset >= _file_size || _total >= _file_size - _offset )
        return std::nullopt;
    const uint64_t next_off = _offset + _total;
    const uint64_t count = std::min<uint64_t>(_file_size - next_off, advise_cap);
    if( count == 0 )
        return std::nullopt;
    return NativeReadAheadRange{.offset = next_off, .count = count};
}

// Stateless random-access VFSFile wrapper for native regular files:
// uses direct POSIX open/fstat/pread/close for regular files (falling back to NativeHost::CreateFile on
// EACCES/EPERM so RoutedIO Admin Mode stays seamless), snapshots (dev, ino, size) on Open() so Size() is
// zero-syscall and never mutates under active views, verifies inode identity on ReadAt(), and closes the
// underlying descriptor immediately after each read so an open viewer window never blocks volume eject.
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

        const int fd = ::open(Path(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if( fd >= 0 ) {
            const auto close_fd = at_scope_end([fd] { ::close(fd); });
            struct stat st{};
            if( ::fstat(fd, &st) != 0 )
                return std::unexpected(Error{Error::POSIX, errno});
            if( S_ISDIR(st.st_mode) )
                return std::unexpected(Error{Error::POSIX, EISDIR});
            if( !S_ISREG(st.st_mode) )
                return std::unexpected(Error{Error::POSIX, EOPNOTSUPP});

            char xbuf[128];
            const ssize_t xlen = ::fgetxattr(fd, "com.apple.TextEncoding", xbuf, sizeof(xbuf) - 1, 0, 0);
            if( xlen > 0 && static_cast<size_t>(xlen) < sizeof(xbuf) ) {
                xbuf[xlen] = '\0';
                m_XAttrEncoding = utility::FromComAppleTextEncodingXAttr(xbuf);
            }
            else {
                m_XAttrEncoding = utility::Encoding::ENCODING_INVALID;
            }
            m_Dev = st.st_dev;
            m_Ino = st.st_ino;
            m_HasIdentity = true;
            m_LastReadOffset.store(kNoReadOffset, std::memory_order_release);
            m_Size.store(static_cast<uint64_t>(st.st_size), std::memory_order_release);
            m_Opened.store(true, std::memory_order_release);
            return {};
        }

        const int open_errno = errno;
        if( open_errno != EACCES && open_errno != EPERM )
            return std::unexpected(Error{Error::POSIX, open_errno});

        // Fallback through Host() for Admin Mode / RoutedIO access.
        const auto st = Host()->Stat(Path(), 0, _cancel_checker);
        if( !st )
            return std::unexpected(st.error());
        if( S_ISDIR(st->mode) )
            return std::unexpected(Error{Error::POSIX, EISDIR});
        if( !S_ISREG(st->mode) )
            return std::unexpected(Error{Error::POSIX, EOPNOTSUPP});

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

        m_Dev = st->dev;
        m_Ino = st->inode;
        m_HasIdentity = true;
        m_XAttrEncoding = EncodingFromXAttr(tmp);
        m_LastReadOffset.store(kNoReadOffset, std::memory_order_release);
        m_Size.store(*sz, std::memory_order_release);
        m_Opened.store(true, std::memory_order_release);
        return {};
    }

    bool IsOpened() const override { return m_Opened.load(std::memory_order_acquire); }

    std::expected<void, Error> Close() override
    {
        m_LastReadOffset.store(kNoReadOffset, std::memory_order_release);
        m_Opened.store(false, std::memory_order_release);
        return {};
    }

    ReadParadigm GetReadParadigm() const override { return ReadParadigm::Random; }

    std::expected<uint64_t, Error> Size() const override
    {
        if( !IsOpened() || !Host() )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        return m_Size.load(std::memory_order_acquire);
    }

    std::expected<size_t, Error> ReadAt(off_t _pos, void *_buf, size_t _size) override
    {
        if( !IsOpened() || !Host() || _pos < 0 )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        if( _size == 0 )
            return size_t{0};

        const int fd = ::open(Path(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if( fd >= 0 ) {
            const auto close_fd = at_scope_end([fd] { ::close(fd); });
            if( m_HasIdentity ) {
                struct stat st{};
                if( ::fstat(fd, &st) != 0 )
                    return std::unexpected(Error{Error::POSIX, errno});
                if( st.st_dev != m_Dev || st.st_ino != m_Ino )
                    return std::unexpected(Error{Error::POSIX, ESTALE});
            }

            size_t total = 0;
            auto *dst = static_cast<uint8_t *>(_buf);
            while( total < _size ) {
                const ssize_t ret = ::pread(fd, dst + total, _size - total, _pos + static_cast<off_t>(total));
                if( ret < 0 ) {
                    if( errno == EINTR )
                        continue;
                    return std::unexpected(Error{Error::POSIX, errno});
                }
                if( ret == 0 )
                    break;
                total += static_cast<size_t>(ret);
            }

            // Hint kernel async readahead in the active scroll direction (forward or backward)
            // without keeping any FD open or allocating user-space prefetch buffers.
            if( total > 0 ) {
                const uint64_t read_off = static_cast<uint64_t>(_pos);
                const uint64_t prev_off = m_LastReadOffset.exchange(read_off, std::memory_order_acq_rel);
                const bool is_backward = (prev_off != kNoReadOffset && read_off < prev_off);
                const uint64_t file_size = m_Size.load(std::memory_order_acquire);
                if( const auto range = NativeViewerReadAheadRange(read_off, total, file_size, is_backward);
                    range && range->offset <= static_cast<uint64_t>(std::numeric_limits<off_t>::max()) ) {
                    struct radvisory advice{};
                    advice.ra_offset = static_cast<off_t>(range->offset);
                    advice.ra_count = static_cast<int>(range->count);
                    std::ignore = ::fcntl(fd, F_RDADVISE, &advice);
                }
            }
            return total;
        }

        const int open_errno = errno;
        if( open_errno != EACCES && open_errno != EPERM )
            return std::unexpected(Error{Error::POSIX, open_errno});

        if( m_HasIdentity ) {
            const auto st = Host()->Stat(Path(), 0);
            if( !st )
                return std::unexpected(st.error());
            if( st->dev != m_Dev || st->inode != m_Ino )
                return std::unexpected(Error{Error::POSIX, ESTALE});
        }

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
    dev_t m_Dev = 0;
    ino_t m_Ino = 0;
    bool m_HasIdentity = false;
    std::atomic_uint64_t m_LastReadOffset{kNoReadOffset};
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

} // namespace nc::viewer

namespace nc::viewer {

namespace {
namespace viewer_controller_detail {

ViewMode ArchiveDefaultModeForController(const nc::config::Config &_config) noexcept
{
    switch( _config.GetInt("viewer.archiveDefaultMode") ) {
        case 1:
            return ViewMode::Hex;
        case 2:
            return ViewMode::Preview;
        default:
            return ViewMode::Archive;
    }
}

std::optional<ViewMode> PlannedDefaultModeForPath(const nc::config::Config &_config, std::string_view _path) noexcept
{
    const std::string preferred_ql_exts = _config.GetString("viewer.quickLookPreferredExtensions");
    FileTypeModeOptions opts;
    opts.archive_default_mode = ArchiveDefaultModeForController(_config);
    opts.quicklook_preferred_extensions = preferred_ql_exts;
    return DefaultModeForFileType(_path, false, opts);
}

} // namespace viewer_controller_detail
} // namespace

// Lightweight metadata-only placeholder attached to FileWindow when Archive mode defers a large
// remote sequential archive. Holds the remote host, path, and stat size without downloading bytes.
class DeferredRemoteArchiveFile final : public VFSFile
{
public:
    DeferredRemoteArchiveFile(std::string_view _path, const VFSHostPtr &_host, uint64_t _size)
        : VFSFile(_path, _host), m_Size(_size)
    {
    }

    std::expected<void, Error> Open(unsigned long /*_open_flags*/,
                                    const VFSCancelChecker & /*_cancel_checker*/) override
    {
        m_Opened = true;
        return {};
    }

    [[nodiscard]] bool IsOpened() const override { return m_Opened; }

    [[nodiscard]] std::expected<void, Error> Close() override
    {
        m_Opened = false;
        return {};
    }

    [[nodiscard]] ReadParadigm GetReadParadigm() const override { return ReadParadigm::Random; }

    [[nodiscard]] std::expected<uint64_t, Error> Size() const override { return m_Size; }

    [[nodiscard]] std::expected<uint64_t, Error> Pos() const override { return 0; }

    [[nodiscard]] bool Eof() const override { return true; }

    std::expected<size_t, Error> Read(void * /*_buf*/, size_t /*_size*/) override
    {
        return std::unexpected(Error{Error::POSIX, EAGAIN});
    }

    std::expected<size_t, Error> ReadAt(off_t _pos, void *_buf, size_t _size) override
    {
        if( !m_Opened || _pos != 0 || _size > 1 )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( _size > 0 )
            std::memset(_buf, 0, _size);
        return _size;
    }

private:
    uint64_t m_Size = 0;
    bool m_Opened = false;
};

struct PendingMode {
    std::optional<ViewMode> mode;
    bool remember = false;
    std::optional<uint64_t> initial_position;
    std::optional<CFRange> initial_selection;
    std::shared_ptr<std::atomic_bool> cancelled;
    bool refresh_requested = false;
    uint64_t lifecycle_gen = 0;
};

struct BackgroundFileOpener {
    std::expected<void, Error> Open(VFSHostPtr _vfs,
                                    const std::string &_path,
                                    int _window_size,
                                    std::optional<uint64_t> _initial_center_offset = std::nullopt,
                                    bool _defer_remote_archive = false,
                                    const VFSCancelChecker &_cancel_checker = {},
                                    std::function<void()> _on_user_cancel = {});

    VFSFilePtr original_file;
    VFSSeqToRandomROWrapperFilePtr seq_wrapper;
    VFSFilePtr work_file;
    std::shared_ptr<nc::vfs::FileWindow> viewer_file_window;
    utility::Encoding xattr_encoding = utility::Encoding::ENCODING_INVALID;
    bool deferred_remote_archive = false;
};

} // namespace nc::viewer

@interface NCViewerViewController ()

@property(nonatomic) NSPopover *goToPositionPopover;
@property(nonatomic) NSTextField *goToPositionValueTextField;
@property(nonatomic) NSPopUpButton *goToPositionKindButton;

@end

@implementation NCViewerViewController {
    std::string m_Path;
    std::string m_GlobalFilePath;
    VFSHostPtr m_VFS;
    VFSFilePtr m_OriginalFile;                   // may be not opened if SeqWrapper is used
    VFSSeqToRandomROWrapperFilePtr m_SeqWrapper; // may be nullptr if underlying VFS supports ReadAt
    VFSFilePtr m_WorkFile;                       // the one actually used
    std::mutex m_ObservationMutex;
    nc::vfs::FileObservationToken m_FileObservationToken;
    std::atomic_bool m_AutomaticFileRefreshScheduled;
    std::shared_ptr<std::atomic_uint64_t> m_LifecycleGeneration;
    uint64_t m_RefreshGeneration;
    std::shared_ptr<std::atomic_bool> m_RefreshCancelFlag;
    uint64_t m_SearchGeneration;
    std::shared_ptr<std::atomic_uint64_t> m_HighlightGeneration;
    dispatch_queue_t m_HighlightQueue;
    uint64_t m_WindowSnapshotEpoch;
    const void *m_CachedSnapshotFileWindow;
    const void *m_CachedSnapshotRawPtr;
    size_t m_CachedSnapshotPos;
    size_t m_CachedSnapshotSize;
    uint64_t m_CachedSnapshotEpoch;
    std::shared_ptr<const std::vector<uint8_t>> m_CachedHighlightSnapshot;
    uint64_t m_IncrementalDebounceGen;
    std::shared_ptr<std::atomic_bool> m_SearchCancelled;
    std::shared_ptr<nc::vfs::FileWindow> m_ViewerFileWindow;
    std::shared_ptr<nc::viewer::SearchWorkerState> m_SearchWorkerState;
    NSString *m_LastSearchQuery;
    nc::utility::Encoding m_LastSearchEncoding;
    nc::viewer::ViewMode m_LastSearchMode;
    bool m_LastSearchRegex;
    bool m_LastSearchCaseSensitive;
    bool m_LastSearchWholePhrase;
    bool m_TableSearchDirty;
    std::optional<uint64_t> m_PendingSearchStartOffset;
    std::optional<size_t> m_LastHighlightedWindowPos;
    bool m_PendingHighlightWrapped;
    bool m_PendingHighlightFromSearchJump;
    std::shared_ptr<nc::base::SerialQueue> m_SearchInFileQueue;
    nc::viewer::History *m_History;
    nc::config::Config *m_Config;
    const nc::utility::ActionsShortcutsManager *m_Shortcuts;
    nc::utility::ActionsShortcutsManager::ObservationTicket m_ShortcutsObservationToken;
    nc::utility::Encoding m_DetectedXAttrEncoding;
    bool m_DeferredRemoteArchive;
    std::optional<nc::viewer::PendingMode> m_PendingMode;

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
        __weak NCViewerViewController *const weak_self = self;
        m_ShortcutsObservationToken = m_Shortcuts->ObserveChanges([weak_self] {
            dispatch_to_main_queue([weak_self] {
                if( NCViewerViewController *const strong_self = weak_self )
                    [strong_self updateSearchNavigationTooltips];
            });
        });
        m_DetectedXAttrEncoding = nc::utility::Encoding::ENCODING_INVALID;
        m_DeferredRemoteArchive = false;
        m_AutomaticFileRefreshScheduled = false;
        m_LifecycleGeneration = std::make_shared<std::atomic_uint64_t>(0);
        m_RefreshGeneration = 0;
        m_SearchGeneration = 0;
        m_HighlightGeneration = std::make_shared<std::atomic_uint64_t>(0);
        m_HighlightQueue =
            dispatch_queue_create("io.github.cfanmaoli.NCFork.ViewerSearchHighlight", DISPATCH_QUEUE_SERIAL);
        m_WindowSnapshotEpoch = 0;
        m_CachedSnapshotFileWindow = nullptr;
        m_CachedSnapshotRawPtr = nullptr;
        m_CachedSnapshotPos = 0;
        m_CachedSnapshotSize = 0;
        m_CachedSnapshotEpoch = 0;
        m_PendingHighlightWrapped = false;
        m_PendingHighlightFromSearchJump = false;
        m_TableSearchDirty = false;
        m_LastSearchQuery = nil;
        m_LastSearchEncoding = nc::utility::Encoding::ENCODING_INVALID;
        m_SearchWorkerState = std::make_shared<SearchWorkerState>();
        [self ensureSearchQueue];

        NSString *const unmount_notif =
            [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                     length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                                   encoding:NSUTF8StringEncoding];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(volumeWillUnmount:)
                                                   name:unmount_notif
                                                 object:nil];

        [self setupGoToPositionPopover];
    }
    return self;
}

- (void)setupGoToPositionPopover
{
    using namespace nc::viewer;
    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 208., 85.)];

    NSTextField *const label = [NSTextField labelWithString:NSLocalizedString(@"Go to", "")];
    label.translatesAutoresizingMaskIntoConstraints = false;
    label.focusRingType = NSFocusRingTypeNone;
    label.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    label.textColor = NSColor.labelColor;
    label.usesSingleLineMode = true;
    [label setContentHuggingPriority:251 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [root addSubview:label];

    NSPopUpButton *const kind_btn = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    kind_btn.translatesAutoresizingMaskIntoConstraints = false;
    NSMenuItem *const pct_item = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Percentage (%)", "")
                                                            action:nil
                                                     keyEquivalent:@"1"];
    pct_item.keyEquivalentModifierMask = NSEventModifierFlagControl;
    pct_item.tag = 0;
    [kind_btn.menu addItem:pct_item];
    NSMenuItem *const off_item = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Offset (B)", "")
                                                            action:nil
                                                     keyEquivalent:@"2"];
    off_item.keyEquivalentModifierMask = NSEventModifierFlagControl;
    off_item.tag = 1;
    [kind_btn.menu addItem:off_item];
    [kind_btn selectItemAtIndex:0];
    [root addSubview:kind_btn];
    self.goToPositionKindButton = kind_btn;

    NSTextField *const value_tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    value_tf.translatesAutoresizingMaskIntoConstraints = false;
    value_tf.focusRingType = NSFocusRingTypeNone;
    value_tf.editable = true;
    value_tf.selectable = true;
    value_tf.bordered = true;
    value_tf.bezeled = true;
    value_tf.drawsBackground = true;
    value_tf.usesSingleLineMode = true;
    value_tf.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    [root addSubview:value_tf];
    self.goToPositionValueTextField = value_tf;

    NSButton *const go_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Go", "")
                                                target:self
                                                action:@selector(onGoToPositionActionClicked:)];
    go_btn.translatesAutoresizingMaskIntoConstraints = false;
    go_btn.bezelStyle = NSBezelStyleRounded;
    go_btn.keyEquivalent = @"\r";
    [root addSubview:go_btn];

    kind_btn.nextKeyView = value_tf;
    value_tf.nextKeyView = go_btn;
    go_btn.nextKeyView = kind_btn;

    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:root.topAnchor constant:20.],
        [label.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.],

        [kind_btn.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:8.],
        [kind_btn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.],
        [kind_btn.firstBaselineAnchor constraintEqualToAnchor:label.firstBaselineAnchor],

        [value_tf.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:8.],
        [value_tf.leadingAnchor constraintGreaterThanOrEqualToAnchor:root.leadingAnchor constant:20.],
        [value_tf.widthAnchor constraintEqualToConstant:80.],

        [go_btn.leadingAnchor constraintEqualToAnchor:value_tf.trailingAnchor constant:8.],
        [go_btn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.],
        [go_btn.centerYAnchor constraintEqualToAnchor:value_tf.centerYAnchor],
        [go_btn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-20.],
        [go_btn.widthAnchor constraintGreaterThanOrEqualToConstant:65.],
    ]];

    NSViewController *const vc = [[NSViewController alloc] init];
    vc.view = root;

    NSPopover *const popover = [[NSPopover alloc] init];
    popover.behavior = NSPopoverBehaviorTransient;
    popover.contentViewController = vc;
    popover.delegate = self;
    self.goToPositionPopover = popover;
}

- (void)dealloc
{
    using namespace nc::viewer;
    dispatch_assert_main_queue();
    m_ShortcutsObservationToken = {};
    Log::Debug("deallocating NCViewerViewController {}", nc::objc_bridge_cast<void>(self));
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [m_View removeObserver:self forKeyPath:@"verticalPositionPercentage"];
    [m_View.footer removeObserver:self forKeyPath:@"mode"];
    [m_View.footer removeObserver:self forKeyPath:@"encoding"];
    [m_View.footer removeObserver:self forKeyPath:@"wrapLines"];
    [m_View.footer removeObserver:self forKeyPath:@"highlightingLanguage"];
    [m_View.footer removeObserver:self forKeyPath:@"hexBytesPerRowMode"];
    [m_View.footer removeObserver:self forKeyPath:@"hexInspectorVisible"];
    m_View.onArchiveStateChanged = nil;
    m_View.onRequestModeSwitch = nil;
    m_View.onTableSearchResultsChanged = nil;
    m_View.searchView.onClose = nil;
    [self clear];
}

- (std::shared_ptr<nc::base::SerialQueue>)ensureSearchQueue
{
    if( !m_SearchInFileQueue ) {
        auto q = std::make_shared<nc::base::SerialQueue>("io.github.cfanmaoli.NCFork.ViewerSearch");
        __weak NCViewerViewController *weak_self = self;
        q->SetOnChange([weak_self] {
            dispatch_to_main_queue([weak_self] {
                if( NCViewerViewController *const strong_self = weak_self )
                    [strong_self onSearchInFileQueueStateChanged];
            });
        });
        m_SearchInFileQueue = std::move(q);
    }
    return m_SearchInFileQueue;
}

- (void)invalidateCachedHighlightSnapshot
{
    ++m_WindowSnapshotEpoch;
    m_CachedHighlightSnapshot.reset();
    m_CachedSnapshotFileWindow = nullptr;
    m_CachedSnapshotRawPtr = nullptr;
    m_CachedSnapshotPos = 0;
    m_CachedSnapshotSize = 0;
    m_CachedSnapshotEpoch = 0;
}

- (void)cancelActiveSearchAndRetireQueue:(bool)_retire_queue
{
    ++m_SearchGeneration;
    m_HighlightGeneration->fetch_add(1, std::memory_order_acq_rel);
    if( m_SearchCancelled )
        m_SearchCancelled->store(true, std::memory_order_release);
    if( m_SearchInFileQueue ) {
        m_SearchInFileQueue->Stop();
        if( _retire_queue ) {
            auto retiring = std::move(m_SearchInFileQueue);
            dispatch_to_background([q = std::move(retiring)]() mutable {
                q->SetOnChange({});
                q->Stop();
                q->Wait();
                q.reset();
            });
        }
    }
    if( _retire_queue )
        m_SearchWorkerState = std::make_shared<nc::viewer::SearchWorkerState>();
}

- (uint64_t)invalidateInFlightRefresh
{
    dispatch_assert_main_queue();
    if( m_RefreshCancelFlag ) {
        m_RefreshCancelFlag->store(true, std::memory_order_release);
        m_RefreshCancelFlag.reset();
    }
    return ++m_RefreshGeneration;
}

- (void)cancelPendingModeTransfer
{
    dispatch_assert_main_queue();
    if( m_PendingMode ) {
        if( m_PendingMode->cancelled )
            m_PendingMode->cancelled->store(true, std::memory_order_release);
        m_PendingMode.reset();
    }
}

- (void)volumeWillUnmount:(NSNotification *)_notification
{
    dispatch_assert_main_queue();
    NSString *const mount_ns = _notification.userInfo[@"path"];
    if( mount_ns == nil || !m_VFS || !m_VFS->IsNativeFS() )
        return;
    const std::string mount_path = mount_ns.fileSystemRepresentationSafe;
    if( !nc::viewer::IsPathUnderMount(m_Path, mount_path) )
        return;

    m_LifecycleGeneration->fetch_add(1, std::memory_order_acq_rel);
    [self invalidateInFlightRefresh];
    m_AutomaticFileRefreshScheduled = false;
    [self cancelPendingModeTransfer];
    [self cancelActiveSearchAndRetireQueue:true];
    {
        const std::lock_guard lock{m_ObservationMutex};
        m_FileObservationToken.reset();
    }
    [m_View releasePreviewForUnmountingMount:mount_path];
}

- (void)clear
{
    dispatch_assert_main_queue();
    m_LifecycleGeneration->fetch_add(1, std::memory_order_acq_rel);
    [self invalidateInFlightRefresh];
    m_AutomaticFileRefreshScheduled = false;
    [self cancelPendingModeTransfer];
    [self cancelActiveSearchAndRetireQueue:true];

    [m_View detachFromFile];
    m_View.searchView.hidden = true;
    m_View.searchView.statusLabel.stringValue = @"";
    m_View.searchView.statusLabel.toolTip = nil;
    m_ViewerFileWindow.reset();
    [self invalidateCachedHighlightSnapshot];
    m_LastSearchQuery = nil;
    m_LastSearchEncoding = nc::utility::Encoding::ENCODING_INVALID;
    m_TableSearchDirty = false;
    m_PendingSearchStartOffset.reset();
    m_LastHighlightedWindowPos.reset();
    m_PendingHighlightWrapped = false;
    m_PendingHighlightFromSearchJump = false;
    m_WorkFile.reset();
    m_SeqWrapper.reset();
    m_OriginalFile.reset();
    m_DeferredRemoteArchive = false;
    m_VFS.reset();
    m_Path.clear();
    m_GlobalFilePath.clear();
    {
        const std::lock_guard lock{m_ObservationMutex};
        m_FileObservationToken.reset();
    }
}

- (void)setFile:(std::string)path at:(VFSHostPtr)vfs
{
    //    dispatch_assert_main_queue();
    // current state checking?

    if( path.empty() || !vfs )
        throw std::logic_error("invalid args for - (void) setFile:(string)path at:(VFSHostPtr)vfs");

    const uint64_t next_gen = m_LifecycleGeneration->fetch_add(1, std::memory_order_acq_rel) + 1;
    if( nc::dispatch_is_main_queue() ) {
        [self cancelPendingModeTransfer];
    }
    else {
        __weak NCViewerViewController *const weak_self = self;
        dispatch_to_main_queue([weak_self, next_gen] {
            if( NCViewerViewController *const strong_self = weak_self;
                strong_self != nil && strong_self->m_PendingMode &&
                strong_self->m_PendingMode->lifecycle_gen < next_gen ) {
                [strong_self cancelPendingModeTransfer];
            }
        });
    }

    m_Path = path;
    m_VFS = vfs;
}

- (bool)performBackgroundOpening
{
    using namespace nc::viewer;
    dispatch_assert_background_queue();

    const uint64_t start_gen = m_LifecycleGeneration->load(std::memory_order_acquire);

    std::optional<uint64_t> initial_offset;
    std::optional<ViewMode> saved_mode;
    if( m_VFS && m_History && m_History->Enabled() ) {
        const std::string global_guess = VFSFile(m_Path, m_VFS).ComposeVerbosePath();
        if( auto saved = m_History->EntryByPath(global_guess) ) {
            const auto options = m_History->Options();
            if( options.position && saved->position > 0 )
                initial_offset = saved->position;
            if( options.mode )
                saved_mode = saved->view_mode;
        }
    }

    const std::optional<ViewMode> planned_mode =
        saved_mode ? saved_mode : viewer_controller_detail::PlannedDefaultModeForPath(*m_Config, m_Path);
    const bool defer_remote_archive =
        (planned_mode == ViewMode::Archive) && m_VFS && !m_VFS->IsNativeFS() && m_VFS != VFSHost::DummyHost();

    BackgroundFileOpener opener;
    const auto open_cancelled = [lifecycle_gen = m_LifecycleGeneration, start_gen] {
        return lifecycle_gen->load(std::memory_order_acquire) != start_gen;
    };
    const std::expected<void, nc::Error> open_err =
        opener.Open(m_VFS, m_Path, self.fileWindowSize, initial_offset, defer_remote_archive, open_cancelled);
    if( !open_err )
        return false;
    if( m_LifecycleGeneration->load(std::memory_order_acquire) != start_gen )
        return false;
    m_OriginalFile = std::move(opener.original_file);
    m_SeqWrapper = std::move(opener.seq_wrapper);
    m_WorkFile = std::move(opener.work_file);
    m_ViewerFileWindow = std::move(opener.viewer_file_window);
    [self invalidateCachedHighlightSnapshot];
    m_LastSearchQuery = nil;
    m_LastSearchEncoding = nc::utility::Encoding::ENCODING_INVALID;
    m_PendingSearchStartOffset.reset();
    m_DetectedXAttrEncoding = opener.xattr_encoding;
    m_DeferredRemoteArchive = opener.deferred_remote_archive;
    m_GlobalFilePath = m_WorkFile->ComposeVerbosePath();

    // Precompute title string without firing KVO off the main thread; -show fires KVO on main.
    NSString *ns_path = [NSString stringWithUTF8StdString:m_GlobalFilePath];
    m_VerboseTitle = [NSString stringWithFormat:localizable::ViewControllerTitleFormat(), ns_path ?: @"..."];

    if( m_Config->GetBool(g_ConfigAutomaticRefresh) ) {
        assert(m_VFS);
        __weak NCViewerViewController *weak_self = self;
        auto token = m_VFS->ObserveFileChanges(m_Path, [weak_self] {
            dispatch_to_main_queue([weak_self] {
                if( NCViewerViewController *const strong_self = weak_self )
                    [strong_self onFileChanged];
            });
        });
        const std::lock_guard lock{m_ObservationMutex};
        if( m_LifecycleGeneration->load(std::memory_order_acquire) == start_gen )
            m_FileObservationToken = std::move(token);
    }

    return true;
}

- (void)show
{
    using namespace nc::viewer;
    dispatch_assert_main_queue();
    [self cancelPendingModeTransfer];
    m_SearchWorkerState = std::make_shared<SearchWorkerState>();
    assert(self.view != nil);
    [self buildTitle];

    const nc::utility::Encoding xattr_hint = m_Config->GetBool(g_ConfigRespectComAppleTextEncoding)
                                                 ? m_DetectedXAttrEncoding
                                                 : nc::utility::Encoding::ENCODING_INVALID;

    // try to load a saved info if any
    if( auto info = m_History->EntryByPath(m_GlobalFilePath) ) {
        auto options = m_History->Options();
        if( options.wrapping )
            m_View.wordWrap = info->wrapping;
        const std::optional<std::string> language = options.language ? info->language : std::nullopt;
        const auto planned_default = viewer_controller_detail::PlannedDefaultModeForPath(*m_Config, m_Path);
        const bool deferred_needs_materialization =
            m_DeferredRemoteArchive && ((options.mode && info->view_mode != ViewMode::Archive) ||
                                        (!options.mode && planned_default != ViewMode::Archive));
        if( deferred_needs_materialization ) {
            const ViewMode target_mode = options.mode ? info->view_mode : planned_default.value_or(ViewMode::Hex);
            const nc::utility::Encoding enc =
                (options.encoding && info->encoding != nc::utility::Encoding::ENCODING_INVALID)
                    ? info->encoding
                    : (xattr_hint != nc::utility::Encoding::ENCODING_INVALID ? xattr_hint
                                                                             : nc::utility::Encoding::ENCODING_UTF8);
            const std::optional<uint64_t> initial_position =
                options.position ? std::optional{info->position} : std::nullopt;
            const std::optional<CFRange> initial_selection =
                options.selection ? std::optional{info->selection} : std::nullopt;
            [m_View setKnownFile:m_ViewerFileWindow encoding:enc mode:ViewMode::Archive language:language];
            [self syncSearchUIForCurrentMode];
            [self materializeDeferredRemoteAndSelectMode:target_mode
                                                remember:false
                                         initialPosition:initial_position
                                        initialSelection:initial_selection];
        }
        else {
            if( options.encoding && options.mode ) {
                [m_View setKnownFile:m_ViewerFileWindow encoding:info->encoding mode:info->view_mode language:language];
            }
            else {
                [m_View setFile:m_ViewerFileWindow encodingHint:xattr_hint];
                if( options.encoding )
                    m_View.encoding = info->encoding;
                if( options.mode )
                    m_View.mode = info->view_mode;
            }
            [self syncSearchUIForCurrentMode];
            if( options.position )
                m_View.verticalPositionInBytes = info->position;
            if( options.selection )
                m_View.selectionInFile = info->selection;
            if( language )
                m_View.language = language.value();
        }
    }
    else if( const auto planned_default = viewer_controller_detail::PlannedDefaultModeForPath(*m_Config, m_Path);
             m_DeferredRemoteArchive && planned_default != ViewMode::Archive ) {
        const nc::utility::Encoding enc =
            (xattr_hint != nc::utility::Encoding::ENCODING_INVALID) ? xattr_hint : nc::utility::Encoding::ENCODING_UTF8;
        [m_View setKnownFile:m_ViewerFileWindow encoding:enc mode:ViewMode::Archive language:std::nullopt];
        [self syncSearchUIForCurrentMode];
        [self materializeDeferredRemoteAndSelectMode:planned_default.value_or(ViewMode::Hex)
                                            remember:false
                                     initialPosition:std::nullopt
                                    initialSelection:std::nullopt];
    }
    else {
        [m_View setFile:m_ViewerFileWindow encodingHint:xattr_hint];
        [self syncSearchUIForCurrentMode];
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
    [m_View.footer addObserver:self forKeyPath:@"hexBytesPerRowMode" options:0 context:nullptr];
    [m_View.footer addObserver:self forKeyPath:@"hexInspectorVisible" options:0 context:nullptr];
    m_View.footer.filePositionClickTarget = self;
    m_View.footer.filePositionClickAction = @selector(onPositionButtonClicked:);

    [self setSearchField:m_View.searchView.searchField];
    [self setSearchProgressIndicator:m_View.searchView.progressIndicator];

    NCViewerSearchView *const sv = m_View.searchView;
    sv.regexButton.target = self;
    sv.regexButton.action = @selector(onSearchFieldMenuRegexAction:);
    sv.regexButton.state =
        m_Config->GetBool(nc::viewer::g_ConfigSearchRegex) ? NSControlStateValueOn : NSControlStateValueOff;
    sv.regexButton.toolTip = nc::viewer::localizable::ViewControllerRegexTooltip();

    sv.previousButton.target = self;
    sv.previousButton.action = @selector(onMainMenuPerformFindPreviousAction:);

    sv.nextButton.target = self;
    sv.nextButton.action = @selector(onMainMenuPerformFindNextAction:);
    [self updateSearchNavigationTooltips];

    __weak NCViewerViewController *const weak_self = self;
    sv.onClose = [weak_self] {
        if( NCViewerViewController *const strong_self = weak_self )
            [strong_self onSearchViewClosed];
    };
    m_View.onArchiveStateChanged = ^{
      if( NCViewerViewController *const strong_self = weak_self )
          [strong_self updateArchiveSearchStatus];
    };
    m_View.onRequestModeSwitch = ^(nc::viewer::ViewMode _target_mode) {
      if( NCViewerViewController *const strong_self = weak_self )
          [strong_self selectViewerMode:_target_mode];
    };
    m_View.onTableSearchResultsChanged = ^(size_t idx, size_t total, bool capped, bool invalid_regex, NSString *err) {
      if( NCViewerViewController *const strong_self = weak_self ) {
          if( strong_self->m_View != nil && strong_self->m_View.mode == nc::viewer::ViewMode::Table &&
              !strong_self->m_View.searchView.hidden ) {
              [strong_self updateTableSearchStatusIndex:idx
                                                  total:total
                                                 capped:capped
                                           invalidRegex:invalid_regex
                                           errorMessage:err];
          }
      }
    };
}

- (void)updateSearchNavigationTooltips
{
    NCViewerSearchView *const sv = m_View.searchView;
    if( sv == nil )
        return;
    auto format_tip = [&](NSString *_base, std::string_view _action) -> NSString * {
        if( m_Shortcuts == nullptr )
            return _base;
        const auto shortcuts = m_Shortcuts->ShortcutsFromAction(_action);
        if( !shortcuts || shortcuts->empty() )
            return _base;
        NSString *const pretty = shortcuts->front().PrettyString();
        return pretty.length > 0 ? [NSString stringWithFormat:@"%@ (%@)", _base, pretty] : _base;
    };
    sv.previousButton.toolTip =
        format_tip(nc::viewer::localizable::ViewControllerFindPreviousTooltip(), "menu.file.find_previous");
    sv.nextButton.toolTip = format_tip(nc::viewer::localizable::ViewControllerFindNextTooltip(), "menu.file.find_next");
}

- (void)updateSearchPlaceholder
{
    if( m_SearchField == nil || m_View == nil )
        return;
    const auto mode = m_View.mode;
    const bool is_archive = (mode == nc::viewer::ViewMode::Archive);
    auto *const cell = static_cast<NSSearchFieldCell *>(m_SearchField.cell);
    if( is_archive )
        cell.placeholderString = nc::viewer::localizable::ViewControllerSearchInArchivePlaceholder();
    else if( mode == nc::viewer::ViewMode::Table )
        cell.placeholderString = nc::viewer::localizable::ViewControllerSearchInTablePlaceholder();
    else if( mode == nc::viewer::ViewMode::Hex )
        cell.placeholderString = nc::viewer::localizable::ViewControllerSearchInHexPlaceholder();
    else
        cell.placeholderString = nc::viewer::localizable::ViewControllerSearchInFilePlaceholder();

    if( NCViewerSearchView *const sv = m_View.searchView ) {
        sv.regexButton.hidden = is_archive;
        sv.previousButton.hidden = is_archive;
        sv.nextButton.hidden = is_archive;
    }
}

- (void)updateTableSearchStatusIndex:(size_t)_idx
                               total:(size_t)_total
                              capped:(bool)_capped
                        invalidRegex:(bool)_invalid_regex
                        errorMessage:(NSString *)_error_message
{
    if( m_View == nil || m_View.searchView == nil )
        return;
    if( _invalid_regex ) {
        m_View.searchView.statusLabel.textColor = NSColor.systemRedColor;
        m_View.searchView.statusLabel.stringValue = nc::viewer::localizable::ViewControllerSearchInvalidRegexStatus();
        m_View.searchView.statusLabel.toolTip = _error_message;
        return;
    }
    NSString *const str = m_SearchField.stringValue ?: @"";
    m_View.searchView.statusLabel.textColor = NSColor.secondaryLabelColor;
    m_View.searchView.statusLabel.toolTip = nil;
    if( str.length == 0 ) {
        m_View.searchView.statusLabel.stringValue = @"";
    }
    else if( _total == 0 ) {
        m_View.searchView.statusLabel.stringValue = nc::viewer::localizable::ViewControllerSearchNotFoundStatus();
    }
    else {
        m_View.searchView.statusLabel.stringValue =
            [NSString stringWithFormat:@"%zu/%zu%@", _idx, _total, _capped ? @"+" : @""];
    }
}

- (void)applyTableSearchFromSearchField
{
    m_TableSearchDirty = false;
    NSString *const str = m_SearchField.stringValue ?: @"";
    const bool case_sensitive = m_Config->GetBool(nc::viewer::g_ConfigSearchCaseSensitive);
    const bool is_regex = m_Config->GetBool(nc::viewer::g_ConfigSearchRegex);
    __weak NCViewerViewController *const weak_self = self;
    [m_View setTableSearchQuery:str
                  caseSensitive:case_sensitive
                        isRegex:is_regex
                     completion:^(size_t idx, size_t total, bool capped, bool invalid_regex, NSString *err) {
                       if( NCViewerViewController *const strong_self = weak_self ) {
                           [strong_self updateTableSearchStatusIndex:idx
                                                               total:total
                                                              capped:capped
                                                        invalidRegex:invalid_regex
                                                        errorMessage:err];
                       }
                     }];
}

- (void)performTableSearchForward:(bool)_forward
{
    if( m_TableSearchDirty || m_SearchField.stringValue.length == 0 ) {
        ++m_IncrementalDebounceGen;
        [self applyTableSearchFromSearchField];
        return;
    }
    __weak NCViewerViewController *const weak_self = self;
    [m_View navigateTableSearchMatchForward:_forward
                                 completion:^(size_t idx, size_t total, bool capped) {
                                   if( NCViewerViewController *const strong_self = weak_self ) {
                                       [strong_self updateTableSearchStatusIndex:idx
                                                                           total:total
                                                                          capped:capped
                                                                    invalidRegex:false
                                                                    errorMessage:nil];
                                   }
                                 }];
}

- (void)syncSearchUIForCurrentMode
{
    if( m_View == nil )
        return;
    const auto mode = m_View.mode;
    [self updateSearchPlaceholder];
    if( m_SearchField != nil ) {
        auto *const cell = static_cast<NSSearchFieldCell *>(m_SearchField.cell);
        cell.searchMenuTemplate =
            (mode == nc::viewer::ViewMode::Archive) ? self.archiveSearchFieldMenu : self.searchFieldMenu;
    }

    if( mode == nc::viewer::ViewMode::Preview ) {
        [self dismissSearchViewIfVisible];
        return;
    }

    if( mode != nc::viewer::ViewMode::Archive )
        [m_View setArchiveFilterQuery:@""];
    if( mode != nc::viewer::ViewMode::Table ) {
        [m_View clearTableSearch];
        m_TableSearchDirty = false;
    }
    if( mode == nc::viewer::ViewMode::Text || mode == nc::viewer::ViewMode::Hex ) {
        m_View.footer.filePosition = [NSString stringWithFormat:@"%2.0f%%", 100.0 * m_View.verticalPositionPercentage];
    }

    if( mode == nc::viewer::ViewMode::Archive ) {
        ++m_IncrementalDebounceGen;
        [self cancelActiveSearchAndRetireQueue:false];
        [m_View setSearchHighlightRanges:{}];
        if( !m_View.searchView.hidden )
            [self applyArchiveFilterFromSearchField];
        else {
            m_View.searchView.statusLabel.stringValue = @"";
            m_View.searchView.statusLabel.toolTip = nil;
        }
    }
    else if( mode == nc::viewer::ViewMode::Table ) {
        ++m_IncrementalDebounceGen;
        [self cancelActiveSearchAndRetireQueue:false];
        [m_View setSearchHighlightRanges:{}];
        m_View.searchView.statusLabel.stringValue = @"";
        m_View.searchView.statusLabel.toolTip = nil;
        if( !m_View.searchView.hidden && m_SearchField.stringValue.length > 0 ) {
            m_TableSearchDirty = true;
            [self applyTableSearchFromSearchField];
        }
    }
    else {
        m_View.searchView.statusLabel.stringValue = @"";
        m_View.searchView.statusLabel.toolTip = nil;
        if( !m_View.searchView.hidden && m_SearchField.stringValue.length > 0 )
            [self refreshWindowSearchHighlightsForActiveSelection:m_View.selectionInFile wrapped:false];
    }
}

- (void)updateArchiveSearchStatus
{
    if( m_View == nil || m_View.searchView == nil )
        return;
    if( m_View.mode != nc::viewer::ViewMode::Archive || m_View.searchView.hidden ) {
        m_View.searchView.statusLabel.stringValue = @"";
        m_View.searchView.statusLabel.toolTip = nil;
        return;
    }
    m_View.searchView.statusLabel.textColor = NSColor.secondaryLabelColor;
    m_View.searchView.statusLabel.toolTip = nil;
    NSString *const str = m_SearchField.stringValue ?: @"";
    if( str.length == 0 || m_View.isArchiveLoading || m_View.isArchiveFiltering ||
        m_View.archiveInspectionStatus != nc::vfs::ArchiveInspectionStatus::Ok ) {
        m_View.searchView.statusLabel.stringValue = @"";
        return;
    }
    const size_t matches = m_View.archiveFilteredMatchCount;
    if( matches == 0 ) {
        m_View.searchView.statusLabel.stringValue =
            m_View.isArchiveTruncated ? nc::viewer::localizable::ArchiveFilterNotFoundInPartialStatus()
                                      : nc::viewer::localizable::ViewControllerSearchNotFoundStatus();
    }
    else {
        m_View.searchView.statusLabel.stringValue =
            [NSString stringWithFormat:nc::viewer::localizable::ArchiveFilterMatchesFormat(), matches];
    }
}

- (void)applyArchiveFilterFromSearchField
{
    NSString *const str = m_SearchField.stringValue ?: @"";
    [m_View setArchiveFilterQuery:str];
    [self updateArchiveSearchStatus];
}

- (bool)dismissSearchViewIfVisible
{
    if( m_View == nil || m_View.searchView == nil || m_View.searchView.hidden )
        return false;
    m_View.searchView.hidden = true;
    [self onSearchViewClosed];
    return true;
}

- (void)onSearchViewClosed
{
    ++m_IncrementalDebounceGen;
    [self cancelActiveSearchAndRetireQueue:false];
    m_LastHighlightedWindowPos.reset();
    m_PendingHighlightWrapped = false;
    m_PendingHighlightFromSearchJump = false;
    [self invalidateCachedHighlightSnapshot];
    [m_View setSearchHighlightRanges:{}];
    [m_View setArchiveFilterQuery:@""];
    [m_View clearTableSearch];
    m_TableSearchDirty = false;
    m_View.searchView.statusLabel.stringValue = @"";
    m_View.searchView.statusLabel.toolTip = nil;
    [m_View.window makeFirstResponder:m_View.keyboardResponder];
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

- (BOOL)control:(NSControl *)control textView:(NSTextView *)_text_view doCommandBySelector:(SEL)commandSelector
{
    if( _text_view.hasMarkedText )
        return false;
    if( control == m_SearchField && commandSelector == @selector(cancelOperation:) ) {
        [self dismissSearchViewIfVisible];
        return true;
    }
    if( control == m_SearchField && commandSelector == @selector(insertNewline:) ) {
        if( m_View.mode == nc::viewer::ViewMode::Archive ) {
            [self applyArchiveFilterFromSearchField];
            return true;
        }
        const bool shift = (NSApp.currentEvent.modifierFlags & NSEventModifierFlagShift) != 0;
        if( m_View.mode == nc::viewer::ViewMode::Table ) {
            [self performTableSearchForward:!shift];
            return true;
        }
        [self performSearchForward:!shift incremental:false];
        return true;
    }
    return false;
}

- (void)controlTextDidChange:(NSNotification *)_notification
{
    if( _notification.object != m_SearchField )
        return;

    if( m_View.mode == nc::viewer::ViewMode::Archive ) {
        const uint64_t debounce_gen = ++m_IncrementalDebounceGen;
        if( m_View.archiveEntryCount > nc::viewer::g_ArchiveFilterDebounceThreshold ) {
            __weak NCViewerViewController *const weak_self = self;
            dispatch_to_main_queue_after(nc::viewer::g_IncrementalSearchDebounce, [weak_self, debounce_gen] {
                if( NCViewerViewController *const strong_self = weak_self;
                    strong_self != nil && strong_self->m_IncrementalDebounceGen == debounce_gen &&
                    strong_self->m_View.mode == nc::viewer::ViewMode::Archive &&
                    !strong_self->m_View.searchView.hidden ) {
                    [strong_self applyArchiveFilterFromSearchField];
                }
            });
        }
        else {
            [self applyArchiveFilterFromSearchField];
        }
        return;
    }

    if( m_View.mode == nc::viewer::ViewMode::Table ) {
        m_TableSearchDirty = true;
        NSString *const query_str = m_SearchField.stringValue ?: @"";
        if( query_str.length == 0 ) {
            ++m_IncrementalDebounceGen;
            [self applyTableSearchFromSearchField];
            return;
        }
        const uint64_t debounce_gen = ++m_IncrementalDebounceGen;
        __weak NCViewerViewController *const weak_self = self;
        dispatch_to_main_queue_after(nc::viewer::g_IncrementalSearchDebounce, [weak_self, debounce_gen] {
            if( NCViewerViewController *const strong_self = weak_self;
                strong_self != nil && strong_self->m_IncrementalDebounceGen == debounce_gen &&
                strong_self->m_View.mode == nc::viewer::ViewMode::Table && !strong_self->m_View.searchView.hidden ) {
                [strong_self applyTableSearchFromSearchField];
            }
        });
        return;
    }

    NSString *const str = m_SearchField.stringValue ?: @"";
    if( str.length == 0 ) {
        ++m_IncrementalDebounceGen;
        [self performSearchForward:true incremental:true];
        return;
    }

    const bool is_regex = m_Config->GetBool(nc::viewer::g_ConfigSearchRegex);
    const bool case_sensitive = m_Config->GetBool(nc::viewer::g_ConfigSearchCaseSensitive);
    const bool whole_phrase = m_Config->GetBool(nc::viewer::g_ConfigSearchForWholePhrase);
    if( is_regex ) {
        const std::string utf8 = str.UTF8String ?: "";
        if( const auto err = nc::viewer::ValidateSearchRegex(utf8, case_sensitive, whole_phrase) ) {
            ++m_IncrementalDebounceGen;
            [m_View setSearchHighlightRanges:{}];
            m_View.searchView.statusLabel.textColor = NSColor.systemRedColor;
            m_View.searchView.statusLabel.stringValue =
                nc::viewer::localizable::ViewControllerSearchInvalidRegexStatus();
            m_View.searchView.statusLabel.toolTip = [NSString stringWithUTF8StdString:*err];
            return;
        }
    }

    // Incremental search on files <= 2 MiB; larger files trigger on Return to keep typing instant.
    if( m_WorkFile && m_WorkFile->Size().value_or(std::numeric_limits<uint64_t>::max()) <=
                          nc::viewer::g_IncrementalSearchMaxFileSize ) {
        const uint64_t debounce_gen = ++m_IncrementalDebounceGen;
        __weak NCViewerViewController *const weak_self = self;
        dispatch_to_main_queue_after(nc::viewer::g_IncrementalSearchDebounce, [weak_self, debounce_gen] {
            if( NCViewerViewController *const strong_self = weak_self;
                strong_self != nil && strong_self->m_IncrementalDebounceGen == debounce_gen &&
                !strong_self->m_View.searchView.hidden ) {
                [strong_self performSearchForward:true incremental:true];
            }
        });
    }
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

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerRegexSearchMenuTitle()
                                      action:@selector(onSearchFieldMenuRegexAction:)
                               keyEquivalent:@""];
    item.state = m_Config->GetBool(g_ConfigSearchRegex);
    item.target = self;
    [menu insertItem:item atIndex:2];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerClearRecentsMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldClearRecentsMenuItemTag;
    [menu insertItem:item atIndex:3];

    item = [NSMenuItem separatorItem];
    item.tag = NSSearchFieldRecentsTitleMenuItemTag;
    [menu insertItem:item atIndex:4];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerRecentSearchesMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldRecentsTitleMenuItemTag;
    [menu insertItem:item atIndex:5];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerRecentsMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldRecentsMenuItemTag;
    [menu insertItem:item atIndex:6];

    return menu;
}

- (NSMenu *)archiveSearchFieldMenu
{
    using namespace nc::viewer;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Archive Filter Menu"];
    NSMenuItem *item;

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerClearRecentsMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldClearRecentsMenuItemTag;
    [menu insertItem:item atIndex:0];

    item = [NSMenuItem separatorItem];
    item.tag = NSSearchFieldRecentsTitleMenuItemTag;
    [menu insertItem:item atIndex:1];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerRecentSearchesMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldRecentsTitleMenuItemTag;
    [menu insertItem:item atIndex:2];

    item = [[NSMenuItem alloc] initWithTitle:localizable::ViewControllerRecentsMenuTitle()
                                      action:nullptr
                               keyEquivalent:@""];
    item.tag = NSSearchFieldRecentsMenuItemTag;
    [menu insertItem:item atIndex:3];

    return menu;
}

- (BOOL)validateMenuItem:(NSMenuItem *)_item
{
    if( _item.action == @selector(onMainMenuPerformFindAction:) ||
        _item.action == @selector(onMainMenuPerformFindNextAction:) ||
        _item.action == @selector(onMainMenuPerformFindPreviousAction:) ) {
        return m_View != nil && m_View.mode != nc::viewer::ViewMode::Preview;
    }
    return true;
}

- (IBAction)onMainMenuPerformFindAction:(id) [[maybe_unused]] _sender
{
    if( m_View == nil || m_View.mode == nc::viewer::ViewMode::Preview )
        return;
    [self updateSearchPlaceholder];
    self.view.searchView.hidden = false;
    [self.view.window makeFirstResponder:m_SearchField];
    if( m_View.mode == nc::viewer::ViewMode::Archive ) {
        [self applyArchiveFilterFromSearchField];
        return;
    }
    if( m_View.mode == nc::viewer::ViewMode::Table ) {
        if( m_SearchField.stringValue.length > 0 ) {
            m_TableSearchDirty = true;
            [self applyTableSearchFromSearchField];
        }
        return;
    }
    if( m_SearchField.stringValue.length > 0 )
        [self refreshWindowSearchHighlightsForActiveSelection:m_View.selectionInFile wrapped:false];
}

- (IBAction)onMainMenuPerformFindNextAction:(id) [[maybe_unused]] _sender
{
    if( m_View == nil || m_View.mode == nc::viewer::ViewMode::Preview )
        return;
    [self updateSearchPlaceholder];
    self.view.searchView.hidden = false;
    if( m_View.mode == nc::viewer::ViewMode::Archive ) {
        [self applyArchiveFilterFromSearchField];
        return;
    }
    if( m_View.mode == nc::viewer::ViewMode::Table ) {
        [self performTableSearchForward:true];
        return;
    }
    [self performSearchForward:true incremental:false];
}

- (IBAction)onMainMenuPerformFindPreviousAction:(id) [[maybe_unused]] _sender
{
    if( m_View == nil || m_View.mode == nc::viewer::ViewMode::Preview )
        return;
    [self updateSearchPlaceholder];
    self.view.searchView.hidden = false;
    if( m_View.mode == nc::viewer::ViewMode::Archive ) {
        [self applyArchiveFilterFromSearchField];
        return;
    }
    if( m_View.mode == nc::viewer::ViewMode::Table ) {
        [self performTableSearchForward:false];
        return;
    }
    [self performSearchForward:false incremental:false];
}

- (nc::viewer::BufferSearchQuery)buildBufferSearchQuery:(NSString *)_str
                                                   mode:(nc::viewer::ViewMode)_mode
                                          caseSensitive:(bool)_case_sensitive
                                            wholePhrase:(bool)_whole_phrase
                                                  regex:(bool)_regex
{
    using namespace nc::viewer;
    const std::string utf8 = _str.UTF8String ?: "";
    if( _mode == ViewMode::Hex && !_regex ) {
        if( const auto parsed = ParseHexBytePattern(utf8) ) {
            return BufferSearchQuery{
                .pattern = std::string(reinterpret_cast<const char *>(parsed->data()), parsed->size()),
                .is_regex = false,
                .case_sensitive = true,
                .whole_word = false,
                .is_hex_bytes = true,
            };
        }
    }
    return BufferSearchQuery{
        .pattern = utf8,
        .is_regex = _regex,
        .case_sensitive = _case_sensitive,
        .whole_word = _whole_phrase,
        .is_hex_bytes = false,
    };
}

- (void)refreshWindowSearchHighlightsForActiveSelection:(CFRange)_selection wrapped:(bool)_wrapped
{
    [self refreshWindowSearchHighlightsForActiveSelection:_selection wrapped:_wrapped debounced:false];
}

- (void)refreshWindowSearchHighlightsForActiveSelection:(CFRange)_selection
                                                wrapped:(bool)_wrapped
                                              debounced:(bool)_debounced
{
    using namespace nc::viewer;
    if( m_View == nil || m_View.searchView.hidden || !m_ViewerFileWindow || !m_ViewerFileWindow->FileOpened() )
        return;

    NSString *const str = m_SearchField.stringValue ?: @"";
    if( str.length == 0 ) {
        m_HighlightGeneration->fetch_add(1, std::memory_order_acq_rel);
        [m_View setSearchHighlightRanges:{}];
        m_View.searchView.statusLabel.stringValue = @"";
        m_View.searchView.statusLabel.toolTip = nil;
        m_LastHighlightedWindowPos.reset();
        return;
    }

    const ViewMode mode = m_View.mode;
    if( mode == ViewMode::Archive || mode == ViewMode::Preview || mode == ViewMode::Table )
        return;
    const bool is_regex = m_Config->GetBool(g_ConfigSearchRegex);
    const bool can_highlight_window =
        (mode == ViewMode::Hex || m_View.encoding == nc::utility::Encoding::ENCODING_UTF8 || is_regex);
    if( !can_highlight_window ) {
        m_HighlightGeneration->fetch_add(1, std::memory_order_acq_rel);
        [m_View setSearchHighlightRanges:{}];
        m_LastHighlightedWindowPos.reset();
        return;
    }

    const uint64_t hl_gen = m_HighlightGeneration->fetch_add(1, std::memory_order_acq_rel) + 1;

    if( _debounced ) {
        __weak NCViewerViewController *const weak_self = self;
        dispatch_to_main_queue_after(std::chrono::milliseconds{40}, [weak_self, hl_gen, _selection, _wrapped] {
            NCViewerViewController *const me = weak_self;
            if( me == nil || me->m_HighlightGeneration->load(std::memory_order_acquire) != hl_gen )
                return;
            [me dispatchWindowSearchHighlightsForGeneration:hl_gen selection:_selection wrapped:_wrapped];
        });
        return;
    }

    [self dispatchWindowSearchHighlightsForGeneration:hl_gen selection:_selection wrapped:_wrapped];
}

- (void)dispatchWindowSearchHighlightsForGeneration:(uint64_t)_hl_gen
                                          selection:(CFRange)_selection
                                            wrapped:(bool)_wrapped
{
    using namespace nc::viewer;
    if( m_View == nil || m_View.searchView.hidden || !m_ViewerFileWindow || !m_ViewerFileWindow->FileOpened() )
        return;
    if( m_HighlightGeneration->load(std::memory_order_acquire) != _hl_gen )
        return;

    NSString *const str = m_SearchField.stringValue ?: @"";
    if( str.length == 0 )
        return;
    const ViewMode mode = m_View.mode;
    if( mode == ViewMode::Archive || mode == ViewMode::Preview || mode == ViewMode::Table )
        return;

    const bool is_regex = m_Config->GetBool(g_ConfigSearchRegex);
    const bool case_sensitive = m_Config->GetBool(g_ConfigSearchCaseSensitive);
    const bool whole_phrase = m_Config->GetBool(g_ConfigSearchForWholePhrase);
    const BufferSearchQuery query = [self buildBufferSearchQuery:str
                                                            mode:mode
                                                   caseSensitive:case_sensitive
                                                     wholePhrase:whole_phrase
                                                           regex:is_regex];

    const size_t window_pos = m_ViewerFileWindow->WindowPos();
    const size_t window_size = m_ViewerFileWindow->WindowSize();
    const size_t file_size = m_ViewerFileWindow->FileSize();
    const auto *const raw_ptr = static_cast<const uint8_t *>(m_ViewerFileWindow->Window());

    // Share the cached immutable window snapshot across repeated queries / option toggles / Find Next
    // on the same window without re-copying hundreds of KiB on the main thread.
    std::shared_ptr<const std::vector<uint8_t>> snapshot;
    if( m_CachedHighlightSnapshot && m_CachedSnapshotFileWindow == m_ViewerFileWindow.get() &&
        m_CachedSnapshotRawPtr == raw_ptr && m_CachedSnapshotPos == window_pos && m_CachedSnapshotSize == window_size &&
        m_CachedSnapshotEpoch == m_WindowSnapshotEpoch ) {
        snapshot = m_CachedHighlightSnapshot;
    }
    else {
        auto fresh = std::make_shared<std::vector<uint8_t>>();
        if( raw_ptr != nullptr && window_size > 0 )
            fresh->assign(raw_ptr, raw_ptr + window_size);
        m_CachedHighlightSnapshot = fresh;
        m_CachedSnapshotFileWindow = m_ViewerFileWindow.get();
        m_CachedSnapshotRawPtr = raw_ptr;
        m_CachedSnapshotPos = window_pos;
        m_CachedSnapshotSize = window_size;
        m_CachedSnapshotEpoch = m_WindowSnapshotEpoch;
        snapshot = std::move(fresh);
    }
    m_LastHighlightedWindowPos = window_pos;

    auto hl_gen_atomic = m_HighlightGeneration;
    __weak NCViewerViewController *const weak_self = self;
    dispatch_async(m_HighlightQueue, ^{
      if( hl_gen_atomic->load(std::memory_order_acquire) != _hl_gen )
          return;
      auto matches = FindAllMatchesInWindow(snapshot->data(), snapshot->size(), window_pos, query);
      if( hl_gen_atomic->load(std::memory_order_acquire) != _hl_gen )
          return;
      dispatch_to_main_queue([weak_self,
                              hl_gen = _hl_gen,
                              window_size,
                              file_size,
                              matches = std::move(matches),
                              _selection,
                              _wrapped]() mutable {
          NCViewerViewController *const me = weak_self;
          if( me == nil || me->m_HighlightGeneration->load(std::memory_order_acquire) != hl_gen || me->m_View == nil ||
              me->m_View.searchView.hidden )
              return;

          if( matches.invalid_regex ) {
              [me->m_View setSearchHighlightRanges:{}];
              me->m_View.searchView.statusLabel.textColor = NSColor.systemRedColor;
              me->m_View.searchView.statusLabel.stringValue = localizable::ViewControllerSearchInvalidRegexStatus();
              me->m_View.searchView.statusLabel.toolTip = [NSString stringWithUTF8StdString:matches.error_message];
              return;
          }

          [me->m_View setSearchHighlightRanges:matches.ranges];

          if( _selection.location < 0 ) {
              me->m_View.searchView.statusLabel.textColor = NSColor.secondaryLabelColor;
              me->m_View.searchView.statusLabel.stringValue = localizable::ViewControllerSearchNotFoundStatus();
              me->m_View.searchView.statusLabel.toolTip = nil;
              return;
          }

          const bool partial_file = window_size < file_size;
          const bool capped = partial_file || matches.total_count > matches.ranges.size();
          size_t match_idx = 0;
          const auto it = std::ranges::lower_bound(matches.ranges, _selection.location, {}, &CFRange::location);
          if( it != matches.ranges.end() && it->location == _selection.location ) {
              match_idx = static_cast<size_t>(it - matches.ranges.begin()) + 1;
          }

          NSString *const wrap_mark = _wrapped ? @" \u21BB" : @"";
          NSString *const cap_mark = capped ? @"+" : @"";
          me->m_View.searchView.statusLabel.textColor = NSColor.secondaryLabelColor;
          if( match_idx > 0 && matches.total_count > 0 ) {
              me->m_View.searchView.statusLabel.stringValue =
                  [NSString stringWithFormat:@"%zu/%zu%@%@", match_idx, matches.total_count, cap_mark, wrap_mark];
          }
          else if( matches.total_count > 0 ) {
              me->m_View.searchView.statusLabel.stringValue =
                  [NSString stringWithFormat:@"%zu%@%@", matches.total_count, cap_mark, wrap_mark];
          }
          else {
              me->m_View.searchView.statusLabel.stringValue = _wrapped ? @"\u21BB" : @"";
          }
          me->m_View.searchView.statusLabel.toolTip = nil;
      });
    });
}

- (void)onSearchFieldAction:(id) [[maybe_unused]] _sender
{
    if( m_View.mode == nc::viewer::ViewMode::Table ) {
        [self performTableSearchForward:true];
        return;
    }
    [self performSearchForward:true incremental:false];
}

- (void)performSearchForward:(bool)_forward incremental:(bool)_incremental
{
    using namespace nc::viewer;
    using nc::vfs::SearchInFile;
    using Options = SearchInFile::Options;

    if( m_View.mode == ViewMode::Archive ) {
        [self applyArchiveFilterFromSearchField];
        return;
    }
    if( m_View.mode == ViewMode::Table ) {
        [self performTableSearchForward:_forward];
        return;
    }

    NSString *str = m_SearchField.stringValue;
    if( str.length == 0 ) {
        [self cancelActiveSearchAndRetireQueue:false];
        m_LastSearchQuery = nil;
        m_PendingSearchStartOffset.reset();
        m_LastHighlightedWindowPos.reset();
        m_View.selectionInFile = CFRangeMake(-1, 0);
        [m_View setSearchHighlightRanges:{}];
        m_View.searchView.statusLabel.stringValue = @"";
        m_View.searchView.statusLabel.toolTip = nil;
        return;
    }

    if( !m_WorkFile )
        return;

    // Cancel any running background search without blocking the main thread.
    if( m_SearchInFileQueue && !m_SearchInFileQueue->Empty() ) {
        [self cancelActiveSearchAndRetireQueue:true];
    }

    const nc::utility::Encoding encoding = m_View.encoding;
    const ViewMode mode = m_View.mode;
    if( mode == ViewMode::Archive || mode == ViewMode::Preview || mode == ViewMode::Table )
        return;
    const bool case_sensitive = m_Config->GetBool(g_ConfigSearchCaseSensitive);
    const bool whole_phrase = m_Config->GetBool(g_ConfigSearchForWholePhrase);
    const bool is_regex = m_Config->GetBool(g_ConfigSearchRegex);
    const bool use_ripgrep = (mode == ViewMode::Hex || encoding == nc::utility::Encoding::ENCODING_UTF8 || is_regex);

    const bool query_changed = m_LastSearchQuery == nil || [str compare:m_LastSearchQuery] != NSOrderedSame ||
                               m_LastSearchEncoding != encoding || m_LastSearchMode != mode ||
                               m_LastSearchRegex != is_regex || m_LastSearchCaseSensitive != case_sensitive ||
                               m_LastSearchWholePhrase != whole_phrase;

    std::optional<uint64_t> explicit_start_offset = m_PendingSearchStartOffset;
    m_PendingSearchStartOffset.reset();

    const CFRange prev_selection = m_View.selectionInFile;
    if( query_changed ) {
        if( !_incremental )
            m_View.selectionInFile = CFRangeMake(-1, 0);
        m_LastSearchQuery = [str copy];
        m_LastSearchEncoding = encoding;
        m_LastSearchMode = mode;
        m_LastSearchRegex = is_regex;
        m_LastSearchCaseSensitive = case_sensitive;
        m_LastSearchWholePhrase = whole_phrase;
        explicit_start_offset = m_View.verticalPositionInBytes;
    }

    // Compute starting byte offset for ripgrep search
    uint64_t start_offset = m_View.verticalPositionInBytes;
    if( explicit_start_offset ) {
        start_offset = *explicit_start_offset;
    }
    else if( _incremental ) {
        start_offset = (prev_selection.location >= 0) ? static_cast<uint64_t>(prev_selection.location)
                                                      : m_View.verticalPositionInBytes;
    }
    else if( prev_selection.location >= 0 ) {
        if( _forward ) {
            const int64_t step = (prev_selection.length > 0) ? prev_selection.length : 1;
            start_offset = static_cast<uint64_t>(prev_selection.location + step);
        }
        else {
            start_offset = static_cast<uint64_t>(prev_selection.location);
        }
    }

    auto opts = Options::None;
    if( case_sensitive )
        opts |= Options::CaseSensitive;
    if( whole_phrase )
        opts |= Options::FindWholePhrase;

    const BufferSearchQuery rg_query = [self buildBufferSearchQuery:str
                                                               mode:mode
                                                      caseSensitive:case_sensitive
                                                        wholePhrase:whole_phrase
                                                              regex:is_regex];

    const uint64_t search_gen = ++m_SearchGeneration;
    auto cancel_flag = std::make_shared<std::atomic_bool>(false);
    m_SearchCancelled = cancel_flag;

    // Capture value/shared-ptr inputs so search window creation, independent VFS Open, and initial
    // window positioning all execute strictly off the main thread (zero UI-thread I/O).
    if( !m_SearchWorkerState )
        m_SearchWorkerState = std::make_shared<SearchWorkerState>();
    const auto worker_state = m_SearchWorkerState;
    const auto queue = [self ensureSearchQueue];
    const VFSFilePtr work_file = m_WorkFile;
    const VFSSeqToRandomROWrapperFilePtr seq_wrapper = m_SeqWrapper;
    const VFSHostPtr vfs = m_VFS;
    const std::string path = m_Path;
    NSString *const query_copy = [str copy];
    __weak NCViewerViewController *const weak_self = self;

    queue->Run([weak_self,
                worker_state,
                work_file,
                seq_wrapper,
                vfs,
                path,
                query_copy,
                encoding,
                opts,
                rg_query,
                use_ripgrep,
                forward = _forward,
                start_offset,
                query_changed,
                explicit_start_offset,
                cancel_flag,
                search_gen]() mutable {
        if( cancel_flag->load(std::memory_order_acquire) )
            return;

        auto search_win = std::move(worker_state->search_win);
        auto search_ptr = std::move(worker_state->search_ptr);
        bool freshly_created = false;
        if( !search_win || (!use_ripgrep && !search_ptr) ) {
            VFSFilePtr search_target;
            if( seq_wrapper ) {
                search_target = seq_wrapper->Share();
            }
            else if( vfs && !vfs->IsNativeFS() && !path.empty() ) {
                if( auto exp = vfs->CreateFile(path); exp && (*exp)->Open(VFSFlags::OF_Read) )
                    search_target = std::move(*exp);
                else
                    search_target = work_file;
            }
            else {
                search_target = work_file;
            }
            if( cancel_flag->load(std::memory_order_acquire) )
                return;

            search_win = std::make_shared<nc::vfs::FileWindow>();
            const uint64_t attach_pos = use_ripgrep ? start_offset : explicit_start_offset.value_or(0);
            const uint64_t fsz = search_target->Size().value_or(0);
            const uint64_t clamped_attach = (fsz > static_cast<uint64_t>(g_SearchWindowSize))
                                                ? std::min(attach_pos, fsz - static_cast<uint64_t>(g_SearchWindowSize))
                                                : 0;
            if( !search_win->Attach(search_target, g_SearchWindowSize, static_cast<size_t>(clamped_attach)) )
                return;
            if( !use_ripgrep )
                search_ptr = std::make_shared<SearchInFile>(*search_win);
            freshly_created = true;
        }

        if( cancel_flag->load(std::memory_order_acquire) )
            return;

        bool found = false;
        bool wrapped = false;
        bool invalid_regex = false;
        std::string error_msg;
        CFRange range = CFRangeMake(-1, 0);

        if( use_ripgrep ) {
            const auto res = SearchInFileWindow(*search_win, start_offset, forward, rg_query, [cancel_flag] {
                return cancel_flag->load(std::memory_order_acquire);
            });
            if( cancel_flag->load(std::memory_order_acquire) || res.status == BufferSearchResult::Status::Cancelled )
                return;
            if( res.status == BufferSearchResult::Status::InvalidRegex ) {
                invalid_regex = true;
                error_msg = res.error_message;
            }
            else if( res.status == BufferSearchResult::Status::Found ) {
                found = true;
                wrapped = res.wrapped;
                range = res.range;
            }
        }
        else {
            search_ptr->SetSearchOptions(opts);
            if( explicit_start_offset ) {
                const uint64_t fsz = search_win->FileSize();
                const uint64_t clamped = (fsz > 0 && *explicit_start_offset < fsz) ? *explicit_start_offset : 0;
                search_ptr->MoveCurrentPosition(clamped);
            }
            if( query_changed || freshly_created || search_ptr->TextSearchString() == nullptr )
                search_ptr->ToggleTextSearch((__bridge CFStringRef)query_copy, encoding);
            if( search_ptr->IsEOF() ) {
                search_ptr->MoveCurrentPosition(0);
                wrapped = true;
            }

            const auto result =
                search_ptr->Search([cancel_flag] { return cancel_flag->load(std::memory_order_acquire); });
            if( cancel_flag->load(std::memory_order_acquire) )
                return;

            found = (result.response == SearchInFile::Response::Found);
            if( found )
                range = CFRangeMake(result.location->offset, result.location->bytes_len);
        }

        worker_state->search_win = search_win;
        worker_state->search_ptr = search_ptr;

        dispatch_to_main_queue(
            [weak_self, found, wrapped, invalid_regex, error_msg = std::move(error_msg), range, search_gen] {
                if( NCViewerViewController *const main_self = weak_self;
                    main_self != nil && main_self->m_SearchGeneration == search_gen ) {
                    if( invalid_regex ) {
                        [main_self->m_View setSearchHighlightRanges:{}];
                        main_self->m_View.searchView.statusLabel.textColor = NSColor.systemRedColor;
                        main_self->m_View.searchView.statusLabel.stringValue =
                            localizable::ViewControllerSearchInvalidRegexStatus();
                        main_self->m_View.searchView.statusLabel.toolTip = [NSString stringWithUTF8StdString:error_msg];
                    }
                    else if( found ) {
                        main_self->m_View.selectionInFile = range;
                        const bool in_current_window =
                            main_self->m_ViewerFileWindow && main_self->m_ViewerFileWindow->FileOpened() &&
                            range.location >= static_cast<CFIndex>(main_self->m_ViewerFileWindow->WindowPos()) &&
                            range.location < static_cast<CFIndex>(main_self->m_ViewerFileWindow->WindowPos() +
                                                                  main_self->m_ViewerFileWindow->WindowSize());
                        if( in_current_window ) {
                            main_self->m_PendingHighlightWrapped = false;
                            main_self->m_PendingHighlightFromSearchJump = false;
                            [main_self->m_View scrollToSelection];
                            [main_self refreshWindowSearchHighlightsForActiveSelection:range wrapped:wrapped];
                        }
                        else {
                            // Wait for the async window move to commit so highlights scan the new window
                            // and preserve the wrap indicator.
                            main_self->m_PendingHighlightWrapped = wrapped;
                            main_self->m_PendingHighlightFromSearchJump = true;
                            [main_self->m_View scrollToSelection];
                        }
                    }
                    else {
                        main_self->m_View.selectionInFile = CFRangeMake(-1, 0);
                        [main_self->m_View setSearchHighlightRanges:{}];
                        main_self->m_View.searchView.statusLabel.textColor = NSColor.secondaryLabelColor;
                        main_self->m_View.searchView.statusLabel.stringValue =
                            localizable::ViewControllerSearchNotFoundStatus();
                        main_self->m_View.searchView.statusLabel.toolTip = nil;
                    }
                }
            });
    });
}

- (void)onSearchInFileQueueStateChanged
{
    dispatch_assert_main_queue();
    if( !m_SearchInFileQueue || m_SearchInFileQueue->Empty() ) {
        [m_SearchProgressIndicator stopAnimation:self];
    }
    else {
        __weak NCViewerViewController *const weak_self = self;
        dispatch_to_main_queue_after(std::chrono::milliseconds{100}, [weak_self] {
            if( NCViewerViewController *const strong_self = weak_self ) {
                if( strong_self->m_SearchInFileQueue && !strong_self->m_SearchInFileQueue->Empty() )
                    [strong_self->m_SearchProgressIndicator startAnimation:strong_self];
            }
        });
    }
}

- (void)onSearchFieldMenuCaseSensitiveAction:(id) [[maybe_unused]] _sender
{
    using namespace nc::viewer;
    [self cancelActiveSearchAndRetireQueue:false];

    const bool new_case_sensitive = !m_Config->GetBool(g_ConfigSearchCaseSensitive);
    m_Config->Set(g_ConfigSearchCaseSensitive, new_case_sensitive);

    auto cell = static_cast<NSSearchFieldCell *>(m_SearchField.cell);
    NSMenu *menu = cell.searchMenuTemplate;
    if( menu.numberOfItems > 0 && [menu itemAtIndex:0].action == @selector(onSearchFieldMenuCaseSensitiveAction:) ) {
        [menu itemAtIndex:0].state = new_case_sensitive;
        cell.searchMenuTemplate = menu;
    }
    if( !m_View.searchView.hidden && m_SearchField.stringValue.length > 0 ) {
        if( m_View.mode == ViewMode::Table ) {
            m_TableSearchDirty = true;
            [self applyTableSearchFromSearchField];
        }
        else {
            [self refreshWindowSearchHighlightsForActiveSelection:m_View.selectionInFile wrapped:false];
        }
    }
}

- (void)onSearchFiledMenuWholePhraseSearch:(id) [[maybe_unused]] _sender
{
    using namespace nc::viewer;
    [self cancelActiveSearchAndRetireQueue:false];

    const bool new_whole_phrase = !m_Config->GetBool(g_ConfigSearchForWholePhrase);
    m_Config->Set(g_ConfigSearchForWholePhrase, new_whole_phrase);

    auto cell = static_cast<NSSearchFieldCell *>(m_SearchField.cell);
    NSMenu *menu = cell.searchMenuTemplate;
    if( menu.numberOfItems > 1 && [menu itemAtIndex:1].action == @selector(onSearchFiledMenuWholePhraseSearch:) ) {
        [menu itemAtIndex:1].state = new_whole_phrase;
        cell.searchMenuTemplate = menu;
    }
    if( !m_View.searchView.hidden && m_SearchField.stringValue.length > 0 )
        [self refreshWindowSearchHighlightsForActiveSelection:m_View.selectionInFile wrapped:false];
}

- (void)onSearchFieldMenuRegexAction:(id) [[maybe_unused]] _sender
{
    using namespace nc::viewer;
    [self cancelActiveSearchAndRetireQueue:false];

    const bool new_regex = !m_Config->GetBool(g_ConfigSearchRegex);
    m_Config->Set(g_ConfigSearchRegex, new_regex);
    m_View.searchView.regexButton.state = new_regex ? NSControlStateValueOn : NSControlStateValueOff;

    auto cell = static_cast<NSSearchFieldCell *>(m_SearchField.cell);
    NSMenu *menu = cell.searchMenuTemplate;
    if( menu.numberOfItems > 2 && [menu itemAtIndex:2].action == @selector(onSearchFieldMenuRegexAction:) ) {
        [menu itemAtIndex:2].state = new_regex;
        cell.searchMenuTemplate = menu;
    }

    if( !m_View.searchView.hidden && m_SearchField.stringValue.length > 0 ) {
        if( m_View.mode == ViewMode::Table ) {
            m_TableSearchDirty = true;
            [self applyTableSearchFromSearchField];
        }
        else {
            [self refreshWindowSearchHighlightsForActiveSelection:m_View.selectionInFile wrapped:false];
        }
    }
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
    using namespace nc::viewer;
    if( NSMenuItem *const second_item = [self.goToPositionKindButton.menu itemWithTag:1] ) {
        second_item.title = (m_View != nil && m_View.mode == ViewMode::Table)
                                ? localizable::ViewControllerGoToRowTitle()
                                : NSLocalizedString(@"Offset (B)", "");
    }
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
        if( m_View != nil && m_View.mode == nc::viewer::ViewMode::Table ) {
            const long long row_1based = std::max<long long>(1LL, string.longLongValue);
            [m_View scrollTableToRow:static_cast<uint64_t>(row_1based - 1)];
            return;
        }
        if( !m_WorkFile )
            return;
        const unsigned long long pos = static_cast<unsigned long long>(std::max<NSInteger>(0, string.integerValue));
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

    [self cancelActiveSearchAndRetireQueue:false];

    self.view.selectionInFile = _selection;
    [self.view scrollToSelection];

    NSString *search_request = [NSString stringWithUTF8StdString:_request];
    m_SearchField.stringValue = search_request ?: @"";

    // Defer search window attachment and positioning to background search execution (zero main-thread I/O).
    m_LastSearchQuery = [search_request copy];
    m_LastSearchEncoding = m_View.encoding;
    m_LastSearchMode = m_View.mode;
    m_LastSearchRegex = m_Config->GetBool(nc::viewer::g_ConfigSearchRegex);
    m_LastSearchCaseSensitive = m_Config->GetBool(nc::viewer::g_ConfigSearchCaseSensitive);
    m_LastSearchWholePhrase = m_Config->GetBool(nc::viewer::g_ConfigSearchForWholePhrase);
    const int64_t next_pos = _selection.location + _selection.length;
    m_PendingSearchStartOffset = next_pos >= 0 ? static_cast<uint64_t>(next_pos) : 0ull;
}

- (bool)isOpened
{
    return m_WorkFile != nullptr;
}

- (void)commitRefresh:(nc::viewer::BackgroundFileOpener &)_opener
{
    [self commitRefresh:_opener targetMode:std::nullopt];
}

- (void)commitRefresh:(nc::viewer::BackgroundFileOpener &)_opener
           targetMode:(std::optional<nc::viewer::ViewMode>)_target_mode
{
    dispatch_assert_main_queue();

    // Never install a metadata-only remote placeholder into a non-Archive byte/preview/table view.
    const nc::viewer::ViewMode effective_mode =
        _target_mode.value_or(m_View != nil ? m_View.mode : nc::viewer::ViewMode::Text);
    if( _opener.deferred_remote_archive && m_View != nil && effective_mode != nc::viewer::ViewMode::Archive )
        return;

    [self invalidateInFlightRefresh];
    [self cancelActiveSearchAndRetireQueue:true];

    // Reset lazy search state; next Cmd+F/Find Next will re-attach cleanly to the refreshed file.
    m_LastSearchQuery = nil;
    m_LastSearchEncoding = nc::utility::Encoding::ENCODING_INVALID;
    m_PendingSearchStartOffset.reset();
    m_LastHighlightedWindowPos.reset();
    m_PendingHighlightWrapped = false;
    m_PendingHighlightFromSearchJump = false;
    [m_View setSearchHighlightRanges:{}];

    m_OriginalFile = std::move(_opener.original_file);
    m_SeqWrapper = std::move(_opener.seq_wrapper);
    m_WorkFile = std::move(_opener.work_file);
    m_ViewerFileWindow = std::move(_opener.viewer_file_window);
    [self invalidateCachedHighlightSnapshot];
    m_DetectedXAttrEncoding = _opener.xattr_encoding;
    m_DeferredRemoteArchive = _opener.deferred_remote_archive;

    [m_View replaceFile:m_ViewerFileWindow targetMode:_target_mode];

    if( m_View.mode == nc::viewer::ViewMode::Archive ) {
        if( !m_View.searchView.hidden )
            [self applyArchiveFilterFromSearchField];
        else
            [m_View setArchiveFilterQuery:@""];
    }
}

- (void)materializeDeferredRemoteAndSelectMode:(nc::viewer::ViewMode)_mode
                                      remember:(bool)_remember
                               initialPosition:(std::optional<uint64_t>)_initial_position
                              initialSelection:(std::optional<CFRange>)_initial_selection
{
    using namespace nc::viewer;
    dispatch_assert_main_queue();
    if( !m_VFS || m_Path.empty() )
        return;

    // Keep footer synced with current mode until download completes (or is cancelled).
    if( m_View.footer.mode != m_View.mode )
        m_View.footer.mode = m_View.mode;

    // Reuse the single in-flight transfer slot if one is already running (or winding down from cancellation).
    if( m_PendingMode ) {
        m_PendingMode->mode = _mode;
        m_PendingMode->remember = m_PendingMode->remember || _remember;
        if( _initial_position )
            m_PendingMode->initial_position = _initial_position;
        if( _initial_selection )
            m_PendingMode->initial_selection = _initial_selection;
        return;
    }

    // Invalidate any earlier standalone refresh so it cannot overwrite the pending materialization.
    [self invalidateInFlightRefresh];

    const VFSHostPtr vfs = m_VFS;
    const std::string path = m_Path;
    const int win_sz = self.fileWindowSize;
    const auto lifecycle_gen = m_LifecycleGeneration;
    const uint64_t expected_gen = lifecycle_gen->load(std::memory_order_acquire);
    const auto cancel_flag = std::make_shared<std::atomic_bool>(false);

    m_PendingMode = PendingMode{
        .mode = _mode,
        .remember = _remember,
        .initial_position = _initial_position,
        .initial_selection = _initial_selection,
        .cancelled = cancel_flag,
        .refresh_requested = false,
        .lifecycle_gen = expected_gen,
    };

    __weak NCViewerViewController *const weak_self = self;
    dispatch_to_background([weak_self, vfs, path, win_sz, _initial_position, lifecycle_gen, expected_gen, cancel_flag] {
        if( !vfs || path.empty() || lifecycle_gen->load(std::memory_order_acquire) != expected_gen )
            return;

        const auto is_cancelled = [cancel_flag, lifecycle_gen, expected_gen] {
            return cancel_flag->load(std::memory_order_acquire) ||
                   lifecycle_gen->load(std::memory_order_acquire) != expected_gen;
        };

        auto on_user_cancel = [weak_self, cancel_flag, lifecycle_gen, expected_gen] {
            cancel_flag->store(true, std::memory_order_release);
            dispatch_or_run_in_main_queue([weak_self, cancel_flag, lifecycle_gen, expected_gen] {
                NCViewerViewController *const strong_self = weak_self;
                if( !strong_self || lifecycle_gen->load(std::memory_order_acquire) != expected_gen )
                    return;
                if( !strong_self->m_PendingMode || strong_self->m_PendingMode->cancelled != cancel_flag )
                    return;
                strong_self->m_PendingMode->mode.reset();
                strong_self->m_PendingMode->remember = false;
                strong_self->m_PendingMode->initial_position.reset();
                strong_self->m_PendingMode->initial_selection.reset();
                if( strong_self->m_View != nil && strong_self->m_View.footer.mode != strong_self->m_View.mode )
                    strong_self->m_View.footer.mode = strong_self->m_View.mode;
            });
        };

        auto opener = std::make_unique<BackgroundFileOpener>();
        if( !is_cancelled() ) {
            const std::expected<void, nc::Error> open_rc =
                opener->Open(vfs, path, win_sz, _initial_position, false, is_cancelled, std::move(on_user_cancel));
            if( !open_rc ) {
                if( !is_cancelled() && open_rc.error() != nc::Error{nc::Error::POSIX, ECANCELED} )
                    Log::Warn("failed to materialize deferred remote file {}, vfs_error: {}", path, open_rc.error());
                opener.reset();
            }
        }
        else {
            opener.reset();
        }

        if( lifecycle_gen->load(std::memory_order_acquire) != expected_gen )
            return;

        dispatch_to_main_queue([weak_self, opener = std::move(opener), lifecycle_gen, expected_gen, cancel_flag] {
            NCViewerViewController *const strong_self = weak_self;
            if( !strong_self || lifecycle_gen->load(std::memory_order_acquire) != expected_gen )
                return;
            if( !strong_self->m_PendingMode || strong_self->m_PendingMode->cancelled != cancel_flag )
                return;

            const auto pending = std::exchange(strong_self->m_PendingMode, std::nullopt);
            const bool abandoned = cancel_flag->load(std::memory_order_acquire);

            if( abandoned || !opener || !pending->mode ) {
                if( strong_self->m_View != nil && strong_self->m_View.footer.mode != strong_self->m_View.mode )
                    strong_self->m_View.footer.mode = strong_self->m_View.mode;

                if( abandoned && pending->mode && strong_self->m_DeferredRemoteArchive ) {
                    [strong_self materializeDeferredRemoteAndSelectMode:*pending->mode
                                                               remember:pending->remember
                                                        initialPosition:pending->initial_position
                                                       initialSelection:pending->initial_selection];
                    if( pending->refresh_requested && strong_self->m_PendingMode )
                        strong_self->m_PendingMode->refresh_requested = true;
                }
                else if( pending->refresh_requested ) {
                    [strong_self onRefresh];
                }
                return;
            }

            [strong_self commitRefresh:*opener targetMode:*pending->mode];
            [strong_self syncSearchUIForCurrentMode];
            if( pending->initial_position )
                strong_self->m_View.verticalPositionInBytes = *pending->initial_position;
            if( pending->initial_selection )
                strong_self->m_View.selectionInFile = *pending->initial_selection;
            if( pending->remember )
                [strong_self saveFileState];
        });
    });
}

- (void)selectViewerMode:(nc::viewer::ViewMode)_mode
{
    dispatch_assert_main_queue();
    if( m_View == nil )
        return;
    // Reject mode switches when no file is attached to m_View (unopened/cleared controller or
    // between performBackgroundOpening and -show), while preserving direct setKnownFile: callers
    // where m_View already has an active mode subview.
    if( m_View.keyboardResponder == nil ) {
        if( m_View.footer.mode != m_View.mode )
            m_View.footer.mode = m_View.mode;
        return;
    }
    if( _mode == nc::viewer::ViewMode::Archive && m_PendingMode ) {
        [self invalidateInFlightRefresh];
        m_PendingMode->mode.reset();
        m_PendingMode->remember = false;
        m_PendingMode->initial_position.reset();
        m_PendingMode->initial_selection.reset();
        if( m_PendingMode->cancelled )
            m_PendingMode->cancelled->store(true, std::memory_order_release);
        m_View.mode = _mode;
        if( m_View.footer.mode != m_View.mode )
            m_View.footer.mode = m_View.mode;
        [self syncSearchUIForCurrentMode];
        return;
    }
    if( self.isOpened && m_DeferredRemoteArchive && _mode != nc::viewer::ViewMode::Archive ) {
        [self materializeDeferredRemoteAndSelectMode:_mode
                                            remember:true
                                     initialPosition:std::nullopt
                                    initialSelection:std::nullopt];
        return;
    }
    // Invalidate any in-flight refresh targeting an earlier mode.
    [self invalidateInFlightRefresh];
    m_View.mode = _mode;
    [self syncSearchUIForCurrentMode];
}

- (void)onRefresh
{
    using namespace nc::viewer;
    dispatch_assert_main_queue();
    if( !m_VFS || m_Path.empty() )
        return;
    if( m_PendingMode ) {
        m_PendingMode->refresh_requested = true;
        return;
    }
    Log::Debug("refresh called");
    const uint64_t current_pos = m_View ? m_View.verticalPositionInBytes : 0;
    const bool stick_to_bottom =
        m_Config->GetBool("viewer.stickToBottomOnRefresh") && m_View != nil && [m_View isAtTheEnd];
    std::optional<uint64_t> center_hint;
    if( stick_to_bottom )
        center_hint = std::numeric_limits<uint64_t>::max();
    else if( current_pos > 0 )
        center_hint = current_pos;
    const VFSHostPtr vfs = m_VFS;
    const std::string path = m_Path;
    const int win_sz = self.fileWindowSize;
    const bool defer_remote_archive =
        m_View != nil && m_View.mode == ViewMode::Archive && !vfs->IsNativeFS() && vfs != VFSHost::DummyHost();
    const auto lifecycle_gen = m_LifecycleGeneration;
    const uint64_t expected_gen = lifecycle_gen->load(std::memory_order_acquire);
    const uint64_t expected_refresh_gen = [self invalidateInFlightRefresh];
    const auto refresh_cancel_flag = std::make_shared<std::atomic_bool>(false);
    m_RefreshCancelFlag = refresh_cancel_flag;

    __weak NCViewerViewController *weak_self = self;
    dispatch_to_background([weak_self,
                            vfs,
                            path,
                            win_sz,
                            center_hint,
                            defer_remote_archive,
                            lifecycle_gen,
                            expected_gen,
                            expected_refresh_gen,
                            refresh_cancel_flag] {
        const auto refresh_cancelled = [refresh_cancel_flag, lifecycle_gen, expected_gen] {
            return refresh_cancel_flag->load(std::memory_order_acquire) ||
                   lifecycle_gen->load(std::memory_order_acquire) != expected_gen;
        };
        if( !vfs || path.empty() || refresh_cancelled() )
            return;

        auto opener = std::make_unique<BackgroundFileOpener>();
        const std::expected<void, nc::Error> open_rc =
            opener->Open(vfs, path, win_sz, center_hint, defer_remote_archive, refresh_cancelled);
        if( !open_rc ) {
            if( !refresh_cancelled() && open_rc.error() != nc::Error{nc::Error::POSIX, ECANCELED} )
                Log::Warn("failed to open a path {}, vfs_error: {}", path, open_rc.error());
            return;
        }
        if( refresh_cancelled() )
            return;

        dispatch_to_main_queue([weak_self,
                                opener = std::move(opener),
                                lifecycle_gen,
                                expected_gen,
                                expected_refresh_gen,
                                refresh_cancel_flag] {
            NCViewerViewController *const strong_self = weak_self;
            if( !strong_self || lifecycle_gen->load(std::memory_order_acquire) != expected_gen ||
                refresh_cancel_flag->load(std::memory_order_acquire) ||
                strong_self->m_RefreshGeneration != expected_refresh_gen || strong_self->m_PendingMode ) {
                return;
            }
            if( opener->deferred_remote_archive && strong_self->m_View != nil &&
                strong_self->m_View.mode != ViewMode::Archive ) {
                return;
            }
            [strong_self commitRefresh:*opener];
        });
    });
}

- (void)onFileChanged
{
    using namespace nc::viewer;
    dispatch_assert_main_queue();
    if( m_AutomaticFileRefreshScheduled || !m_VFS || m_Path.empty() )
        return;
    m_AutomaticFileRefreshScheduled = true;
    const auto lifecycle_gen = m_LifecycleGeneration;
    const uint64_t expected_gen = lifecycle_gen->load(std::memory_order_acquire);
    __weak NCViewerViewController *weak_self = self;
    dispatch_to_main_queue_after(g_AutomaticRefreshDelay, [weak_self, lifecycle_gen, expected_gen] {
        if( NCViewerViewController *const strong_self = weak_self ) {
            if( lifecycle_gen->load(std::memory_order_acquire) != expected_gen )
                return;
            strong_self->m_AutomaticFileRefreshScheduled = false;
            [strong_self onRefresh];
        }
    });
}

- (bool)viewerHasKeyboardFocus
{
    NSWindow *const window = m_View.window;
    if( !window )
        return true; // Headless controller tests without a window
    NSResponder *const responder = window.firstResponder;
    if( responder == m_View )
        return true;
    // Dedicated Viewer hosts (same-window, separate window, sheet) set window.nextResponder = self;
    // in Quick Look mode the preview view may decline first responder and leave firstResponder on window.
    if( responder == window && window.nextResponder == self )
        return true;
    if( NSView *const view = nc::objc_cast<NSView>(responder) )
        return [view isDescendantOf:m_View];
    return false;
}

- (BOOL)performKeyEquivalent:(NSEvent *)_event
{
    using namespace nc::viewer;
    if( !m_View || m_View.hiddenOrHasHiddenAncestor || ![self viewerHasKeyboardFocus] )
        return false;
    struct Tags {
        int toggle_text = -1;
        int toggle_hex = -1;
        int toggle_preview = -1;
        int toggle_archive = -1;
        int toggle_table = -1;
        int show_goto = -1;
        int refresh = -1;
    };
    static const Tags tags = [&] {
        Tags t;
        t.toggle_text = m_Shortcuts->TagFromAction("viewer.toggle_text").value();
        t.toggle_hex = m_Shortcuts->TagFromAction("viewer.toggle_hex").value();
        t.toggle_preview = m_Shortcuts->TagFromAction("viewer.toggle_preview").value();
        t.toggle_archive = m_Shortcuts->TagFromAction("viewer.toggle_archive").value_or(-1);
        t.toggle_table = m_Shortcuts->TagFromAction("viewer.toggle_table").value_or(-1);
        t.show_goto = m_Shortcuts->TagFromAction("viewer.show_goto").value();
        t.refresh = m_Shortcuts->TagFromAction("viewer.refresh").value();
        return t;
    }();

    int active_tags[7];
    size_t active_count = 0;
    active_tags[active_count++] = tags.toggle_text;
    active_tags[active_count++] = tags.toggle_hex;
    active_tags[active_count++] = tags.toggle_preview;
    if( tags.toggle_archive >= 0 )
        active_tags[active_count++] = tags.toggle_archive;
    if( tags.toggle_table >= 0 )
        active_tags[active_count++] = tags.toggle_table;
    active_tags[active_count++] = tags.show_goto;
    active_tags[active_count++] = tags.refresh;

    const auto event_shortcut = nc::utility::ActionShortcut(nc::utility::ActionShortcut::EventData(_event));
    const std::optional<int> event_action_tag =
        m_Shortcuts->FirstOfActionTagsFromShortcut({active_tags, active_count}, event_shortcut, "viewer.");

    if( event_action_tag == tags.toggle_text ) {
        [self selectViewerMode:ViewMode::Text];
        return true;
    }
    if( event_action_tag == tags.toggle_hex ) {
        [self selectViewerMode:ViewMode::Hex];
        return true;
    }
    if( event_action_tag == tags.toggle_preview ) {
        [self selectViewerMode:ViewMode::Preview];
        return true;
    }
    if( tags.toggle_archive >= 0 && event_action_tag == tags.toggle_archive ) {
        [self selectViewerMode:ViewMode::Archive];
        return true;
    }
    if( tags.toggle_table >= 0 && event_action_tag == tags.toggle_table ) {
        [self selectViewerMode:ViewMode::Table];
        return true;
    }
    if( event_action_tag == tags.show_goto ) {
        if( m_View.mode == ViewMode::Preview || m_View.mode == ViewMode::Archive ) {
            NSBeep();
            return true;
        }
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
        // The view also updates the footer when opening a file. Only a mismatch is a user choice.
        if( [_key_path isEqualToString:@"mode"] && m_View.mode != m_View.footer.mode )
            [self selectViewerMode:m_View.footer.mode];
        if( [_key_path isEqualToString:@"mode"] )
            [self syncSearchUIForCurrentMode];
        if( [_key_path isEqualToString:@"encoding"] ) {
            m_View.encoding = m_View.footer.encoding;
            if( !m_View.searchView.hidden && m_SearchField.stringValue.length > 0 )
                [self refreshWindowSearchHighlightsForActiveSelection:m_View.selectionInFile wrapped:false];
        }
        if( [_key_path isEqualToString:@"wrapLines"] ) {
            m_View.wordWrap = m_View.footer.wrapLines;
        }
        if( [_key_path isEqualToString:@"highlightingLanguage"] ) {
            m_View.language = m_View.footer.highlightingLanguage;
        }
        if( [_key_path isEqualToString:@"hexBytesPerRowMode"] ) {
            m_View.hexBytesPerRowMode = m_View.footer.hexBytesPerRowMode;
        }
        if( [_key_path isEqualToString:@"hexInspectorVisible"] ) {
            m_View.hexInspectorVisible = m_View.footer.hexInspectorVisible;
        }
    }
    else if( _object == m_View ) {
        if( [_key_path isEqualToString:@"verticalPositionPercentage"] ) {
            if( m_View.mode != nc::viewer::ViewMode::Table ) {
                m_View.footer.filePosition =
                    [NSString stringWithFormat:@"%2.0f%%", 100.0 * m_View.verticalPositionPercentage];
            }
            if( !m_View.searchView.hidden && m_SearchField.stringValue.length > 0 && m_ViewerFileWindow &&
                m_ViewerFileWindow->FileOpened() && m_LastHighlightedWindowPos != m_ViewerFileWindow->WindowPos() ) {
                const bool wrapped = std::exchange(m_PendingHighlightWrapped, false);
                const bool from_jump = std::exchange(m_PendingHighlightFromSearchJump, false);
                [self refreshWindowSearchHighlightsForActiveSelection:m_View.selectionInFile
                                                              wrapped:wrapped
                                                            debounced:!from_jump];
            }
        }
    }
}

@end

namespace nc::viewer {

std::expected<void, Error> BackgroundFileOpener::Open(VFSHostPtr _vfs,
                                                      const std::string &_path,
                                                      int _window_size,
                                                      std::optional<uint64_t> _initial_center_offset,
                                                      const bool _defer_remote_archive,
                                                      const VFSCancelChecker &_cancel_checker,
                                                      std::function<void()> _on_user_cancel)
{
    using namespace nc::viewer;
    dispatch_assert_background_queue();
    assert(_vfs);

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    if( _vfs->IsNativeFS() ) {
        auto stateless = std::make_shared<StatelessNativeReadOnlyFile>(_path, _vfs);
        if( const std::expected<void, Error> open_err = stateless->Open(VFSFlags::OF_Read, _cancel_checker); !open_err )
            return open_err;
        xattr_encoding = stateless->DetectedXAttrEncoding();
        original_file = stateless;
        work_file = stateless;
    }
    else {
        if( const std::expected<std::shared_ptr<VFSFile>, Error> exp = _vfs->CreateFile(_path, _cancel_checker); exp )
            original_file = *exp;
        else
            return std::unexpected(exp.error());

        if( original_file->GetReadParadigm() < VFSFile::ReadParadigm::Random ) {
            if( _defer_remote_archive ) {
                const std::expected<VFSStat, Error> st = _vfs->Stat(_path, 0, _cancel_checker);
                if( _cancel_checker && _cancel_checker() )
                    return std::unexpected(Error{Error::POSIX, ECANCELED});
                if( st && !S_ISDIR(st->mode) &&
                    st->size > nc::vfs::ArchiveInspectionOptions{}.remote_auto_scan_limit ) {
                    auto deferred = std::make_shared<DeferredRemoteArchiveFile>(_path, _vfs, st->size);
                    if( const auto open_rc = deferred->Open(VFSFlags::OF_Read, _cancel_checker); !open_rc )
                        return open_rc;
                    work_file = deferred;
                    viewer_file_window = std::make_shared<nc::vfs::FileWindow>();
                    if( const std::expected<void, Error> res = viewer_file_window->Attach(work_file, 1, 0); !res )
                        return std::unexpected(res.error());
                    deferred_remote_archive = true;
                    return {};
                }
            }

            if( _cancel_checker && _cancel_checker() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});

            // we need to read a file into temporary mem/file storage to access it randomly
            ProcessSheetController *const proc = [ProcessSheetController new];
            proc.title = localizable::ViewControllerOpeningFileTitle();
            if( _on_user_cancel ) {
                const auto on_cancel = std::make_shared<std::function<void()>>(std::move(_on_user_cancel));
                proc.OnCancelOperation = ^{
                  (*on_cancel)();
                };
            }
            [proc Show];
            const auto close_proc = at_scope_end([proc] { [proc Close]; });

            const auto wrapper = std::make_shared<VFSSeqToRandomROWrapperFile>(original_file);
            const std::expected<void, Error> open_rc = wrapper->Open(
                VFSFlags::OF_Read,
                [proc, _cancel_checker] { return proc.userCancelled || (_cancel_checker && _cancel_checker()); },
                [proc](uint64_t _bytes, uint64_t _total) {
                    if( _total > 0 )
                        proc.progress = double(_bytes) / double(_total);
                });
            if( !open_rc )
                return open_rc;

            seq_wrapper = wrapper;
            work_file = wrapper;
        }
        else { // just open input file
            if( const std::expected<void, Error> open_err = original_file->Open(VFSFlags::OF_Read, _cancel_checker);
                !open_err ) {
                return open_err;
            }
            xattr_encoding = EncodingFromXAttr(original_file);
            work_file = original_file;
        }
    }

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    uint64_t desired_pos = 0;
    if( _initial_center_offset ) {
        const uint64_t file_size = work_file->Size().value_or(0);
        const uint64_t win_sz = std::min<uint64_t>(file_size, static_cast<uint64_t>(std::max(_window_size, 1)));
        if( file_size > win_sz ) {
            const uint64_t max_win_pos = file_size - win_sz;
            if( *_initial_center_offset == std::numeric_limits<uint64_t>::max() ||
                *_initial_center_offset >= file_size ) {
                desired_pos = max_win_pos;
            }
            else {
                const uint64_t half_win = win_sz / 2;
                desired_pos = (*_initial_center_offset > half_win)
                                  ? std::min(*_initial_center_offset - half_win, max_win_pos)
                                  : 0;
            }
        }
    }

    // Single-pass attach directly at desired_pos (zero double-read when opening mid-file or tailing).
    viewer_file_window = std::make_shared<nc::vfs::FileWindow>();
    if( const std::expected<void, Error> res = viewer_file_window->Attach(work_file, _window_size, desired_pos); !res )
        return std::unexpected(res.error());

    return {};
}

} // namespace nc::viewer
