// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ViewerView.h"
#include "FileTypeMode.h"
#include "Highlighting/SettingsStorage.h"
#include <Utility/HexadecimalColor.h>
#include <Utility/NSView+Sugar.h>
#include <Utility/DataBlockAnalysis.h>
#include <Utility/TemporaryFileStorage.h>
#include <Utility/ObjCpp.h>
#include <Config/Config.h>
#include "DataBackend.h"
#include <Base/dispatch_cpp.h>
#include <VFS/VFS.h>

#include "ArchiveModeView.h"
#include "HexModeView.h"
#include "PreviewModeView.h"
#include "TableModeView.h"
#include "TextModeView.h"
#include "Theme.h"
#include "ViewerFooter.h"
#include "ViewerSearchView.h"
#include <Viewer/Localizable.h>
#include <algorithm>
#include <atomic>

namespace nc::viewer {

static const auto g_ConfigDefaultEncoding = "viewer.defaultEncoding";
static const auto g_ConfigAutoDetectEncoding = "viewer.autoDetectEncoding";
static const auto g_ConfigStickToBottomOnRefresh = "viewer.stickToBottomOnRefresh";
static const auto g_ConfigEnableSyntaxHighlighting = "viewer.enableHighlighting";
static const auto g_ConfigArchiveDefaultMode = "viewer.archiveDefaultMode";
static const auto g_ConfigQuickLookPreferredExtensions = "viewer.quickLookPreferredExtensions";
static const auto g_ConfigQuickLookHazardousExtensionsList = "filePanel.presentation.quickLookHazardousExtensionsList";
static constexpr uint64_t g_MaxVFSPreviewExtractBytes = 64ULL * 1024 * 1024;
static constexpr CGFloat g_ViewerFooterHeight = 20.;

static ViewMode ArchiveDefaultModeFromConfig(const nc::config::Config &_config) noexcept
{
    switch( _config.GetInt(g_ConfigArchiveDefaultMode) ) {
        case 1:
            return ViewMode::Hex;
        case 2:
            return ViewMode::Preview;
        default:
            return ViewMode::Archive;
    }
}

} // namespace nc::viewer

@implementation NCViewerView {
    std::shared_ptr<nc::vfs::FileWindow> m_File;     // may be nullptr
    std::shared_ptr<nc::viewer::DataBackend> m_Data; // may be nullptr

    std::shared_ptr<nc::viewer::VFSPreviewCache> m_PreviewCache;
    std::optional<std::filesystem::path> m_PinnedPreviewPath;
    std::shared_ptr<std::atomic_ullong> m_PreviewExtractTicket;

    dispatch_queue_t m_WindowMoveQueue;
    uint64_t m_WindowMoveGeneration;
    bool m_WindowMoveInFlight;
    bool m_HasPendingWindowMove;
    int64_t m_PendingWindowMovePos;
    void (^m_PendingWindowMoveCompletion)(std::expected<void, nc::Error>);

    // layout
    bool m_WrapWords;
    nc::viewer::HexBytesPerRowMode m_HexBytesPerRowMode;
    bool m_HexInspectorVisible;

    NSView<NCViewerImplementationProtocol> *m_View;
    NCViewerFooter *m_Footer;
    NCViewerSearchView *m_SearchView;

    uint64_t m_VerticalPositionInBytes;
    double m_VerticalPositionPercentage;

    CFRange m_SelectionInFile;           // in bytes, raw position within whole file
    CFRange m_SelectionInWindow;         // in bytes, whithin current window positio
                                         // updated when windows moves, regarding current selection in bytes
    CFRange m_SelectionInWindowUnichars; // in UniChars, whithin current window position,
                                         // updated when windows moves, regarding current selection
                                         // in bytes
    std::string m_HighlightingLanguage;
    std::vector<CFRange> m_SearchHighlightRanges;
    nc::utility::TemporaryFileStorage *m_TempFileStorage;
    nc::config::Config *m_Config;
    nc::viewer::hl::SettingsStorage *m_HighlightingSettings;
    std::unique_ptr<nc::viewer::Theme> m_Theme;
    std::array<nc::config::Token, 1> m_ConfigObservers;
    void (^m_OnArchiveStateChanged)(void);
    void (^m_OnRequestModeSwitch)(nc::viewer::ViewMode);
    void (^m_OnTableSearchResultsChanged)(size_t, size_t, bool, bool, NSString *);
}

@synthesize verticalPositionPercentage = m_VerticalPositionPercentage;
@synthesize hotkeyDelegate;
@synthesize onArchiveStateChanged = m_OnArchiveStateChanged;
@synthesize onRequestModeSwitch = m_OnRequestModeSwitch;
@synthesize onTableSearchResultsChanged = m_OnTableSearchResultsChanged;

- (id)initWithFrame:(NSRect)frame
             tempStorage:(nc::utility::TemporaryFileStorage &)_temp_storage
                  config:(nc::config::Config &)_config
                   theme:(std::unique_ptr<nc::viewer::Theme>)_theme
    highlightingSettings:(nc::viewer::hl::SettingsStorage &)_hl_settings
{
    self = [super initWithFrame:frame];
    if( self ) {

        m_TempFileStorage = &_temp_storage;
        m_Config = &_config;
        m_HighlightingSettings = &_hl_settings;
        m_Theme = std::move(_theme);
        [self commonInit];
    }

    return self;
}

- (void)commonInit
{
    using namespace nc::viewer;
    m_VerticalPositionPercentage = 0.;
    m_VerticalPositionInBytes = 0;
    m_WrapWords = true;
    m_HexBytesPerRowMode = HexBytesPerRowMode::Auto;
    m_HexInspectorVisible = true;
    m_SelectionInFile = CFRangeMake(-1, 0);
    m_SelectionInWindow = CFRangeMake(-1, 0);
    m_SelectionInWindowUnichars = CFRangeMake(-1, 0);
    m_PreviewExtractTicket = std::make_shared<std::atomic_ullong>(0);
    m_WindowMoveQueue = dispatch_queue_create("io.github.cfanmaoli.NCFork.ViewerWindowMove", DISPATCH_QUEUE_SERIAL);
    m_WindowMoveGeneration = 0;
    m_WindowMoveInFlight = false;
    m_HasPendingWindowMove = false;
    m_PendingWindowMovePos = 0;
    m_PendingWindowMoveCompletion = nil;

    [self reloadAppearance];

    __weak NCViewerView *weak_self = self;
    m_Theme->ObserveChanges([weak_self] {
        if( const auto strong_self = weak_self )
            [strong_self reloadAppearance];
    });

    m_ConfigObservers[0] =
        m_Config->Observe(g_ConfigEnableSyntaxHighlighting,
                          nc::objc_callback_to_main_queue(self, @selector(configEnableSyntaxHighlightingChanged)));

    m_Footer = [[NCViewerFooter alloc] initWithFrame:NSMakeRect(0, 0, 0, 0)
                        andHighlightingSyntaxStorage:*m_HighlightingSettings];
    m_Footer.translatesAutoresizingMaskIntoConstraints = false;
    [self addSubview:m_Footer];

    m_SearchView = [[NCViewerSearchView alloc] initWithFrame:NSMakeRect(0, 0, 0, 0)];
    m_SearchView.translatesAutoresizingMaskIntoConstraints = false;
    m_SearchView.hidden = true;
    [self addSubview:m_SearchView positioned:NSWindowAbove relativeTo:nil];

    const auto views = NSDictionaryOfVariableBindings(m_Footer, m_SearchView);
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(==0)-[m_Footer]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:[m_Footer(==height)]-(==0)-|"
                                                                 options:0
                                                                 metrics:@{@"height": @(g_ViewerFooterHeight)}
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(>=20)-[m_SearchView]-(==34)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(==12)-[m_SearchView]"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
}

- (void)reloadAppearance
{
    if( [m_View respondsToSelector:@selector(themeHasChanged)] )
        [m_View themeHasChanged];
}

- (void)configEnableSyntaxHighlightingChanged
{
    using namespace nc::viewer;
    if( [m_View respondsToSelector:@selector(syntaxHighlightingEnabled:)] )
        [m_View syntaxHighlightingEnabled:m_Config->GetBool(g_ConfigEnableSyntaxHighlighting)];
}

- (BOOL)isOpaque
{
    return YES;
}

- (void)drawFocusRingMask
{
    NSRectFill(self.focusRingMaskBounds);
}

- (NSRect)focusRingMaskBounds
{
    return self.bounds;
}

- (void)resetCursorRects
{
    if( m_View && ![m_View isKindOfClass:NCViewerPreviewModeView.class] &&
        ![m_View isKindOfClass:NCViewerArchiveModeView.class] && ![m_View isKindOfClass:NCViewerTableModeView.class] ) {
        [self addCursorRect:m_View.frame cursor:NSCursor.IBeamCursor];
    }
}

- (void)dealloc
{
    [self cancelPendingWindowMoves];
    if( m_PreviewExtractTicket )
        m_PreviewExtractTicket->fetch_add(1, std::memory_order_acq_rel);
    if( auto *preview_view = nc::objc_cast<NCViewerPreviewModeView>(m_View) )
        [preview_view releasePreviewForUnmount];
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        [archive_view cancelInspection];
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) )
        [table_view cancelBackgroundWork];
    m_OnArchiveStateChanged = nil;
    m_OnRequestModeSwitch = nil;
    m_OnTableSearchResultsChanged = nil;
    m_View = nil;
    [self unpinActivePreviewPath];
}

- (std::shared_ptr<nc::viewer::VFSPreviewCache>)previewCache
{
    return m_PreviewCache;
}

- (void)setPreviewCache:(std::shared_ptr<nc::viewer::VFSPreviewCache>)_preview_cache
{
    if( m_PreviewCache == _preview_cache )
        return;
    [self unpinActivePreviewPath];
    m_PreviewCache = std::move(_preview_cache);
}

- (std::shared_ptr<nc::viewer::VFSPreviewCache>)ensurePreviewCache
{
    if( !m_PreviewCache && m_TempFileStorage != nullptr ) {
        m_PreviewCache =
            std::make_shared<nc::viewer::VFSPreviewCache>(*m_TempFileStorage, nc::viewer::g_MaxVFSPreviewExtractBytes);
    }
    return m_PreviewCache;
}

- (void)unpinActivePreviewPath
{
    if( !m_PinnedPreviewPath )
        return;
    if( m_PreviewCache )
        m_PreviewCache->UnpinPath(*m_PinnedPreviewPath);
    m_PinnedPreviewPath.reset();
}

- (void)setFile:(std::shared_ptr<nc::vfs::FileWindow>)_file encodingHint:(nc::utility::Encoding)_encoding_hint
{
    using namespace nc;
    using namespace nc::viewer;
    StaticDataBlockAnalysis stat;
    DoStaticDataBlockAnalysis(_file->Window(), _file->WindowSize(), &stat);

    utility::Encoding encoding = _encoding_hint;
    if( encoding == utility::Encoding::ENCODING_INVALID ) {
        encoding = utility::EncodingFromName(m_Config->GetString(g_ConfigDefaultEncoding).c_str());
        if( encoding == utility::Encoding::ENCODING_INVALID )
            encoding = utility::Encoding::ENCODING_UTF8;
        if( m_Config->GetBool(g_ConfigAutoDetectEncoding) ) {
            if( stat.likely_utf16_le ) {
                encoding = utility::Encoding::ENCODING_UTF16LE;
            }
            else if( stat.likely_utf16_be ) {
                encoding = utility::Encoding::ENCODING_UTF16BE;
            }
            else if( stat.can_be_utf8 ) {
                encoding = utility::Encoding::ENCODING_UTF8;
            }
            else if( encoding == utility::Encoding::ENCODING_UTF8 || encoding == utility::Encoding::ENCODING_UTF16LE ||
                     encoding == utility::Encoding::ENCODING_UTF16BE ) {
                encoding = utility::Encoding::ENCODING_MACOS_ROMAN_WESTERN;
            }
        }
    }

    const std::string_view file_path = (_file && _file->File()) ? std::string_view{_file->File()->Path()} : "";
    const std::filesystem::path filename = std::filesystem::path{file_path}.filename();
    const bool has_syntax = m_HighlightingSettings && m_HighlightingSettings->Language(filename.native()).has_value();
    std::string preferred_ql_exts;
    FileTypeModeOptions mode_options;
    if( m_Config != nullptr ) {
        preferred_ql_exts = m_Config->GetString(g_ConfigQuickLookPreferredExtensions);
        mode_options.archive_default_mode = ArchiveDefaultModeFromConfig(*m_Config);
        mode_options.quicklook_preferred_extensions = preferred_ql_exts;
    }
    const ViewMode mode = DefaultModeForFileType(file_path, has_syntax, mode_options)
                              .value_or(stat.is_binary ? ViewMode::Hex : ViewMode::Text);

    [self setKnownFile:_file encoding:encoding mode:mode language:std::nullopt];
}

- (void)setKnownFile:(std::shared_ptr<nc::vfs::FileWindow>)_file
            encoding:(nc::utility::Encoding)_encoding
                mode:(nc::viewer::ViewMode)_mode
            language:(const std::optional<std::string> &)_language
{
    using namespace nc::viewer;
    assert(_encoding != nc::utility::Encoding::ENCODING_INVALID);

    [self cancelPendingWindowMoves];
    if( m_PreviewExtractTicket )
        m_PreviewExtractTicket->fetch_add(1, std::memory_order_acq_rel);
    if( m_View ) {
        if( auto *preview_view = nc::objc_cast<NCViewerPreviewModeView>(m_View) )
            [preview_view releasePreviewForUnmount];
        if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
            [archive_view cancelInspection];
        if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) )
            [table_view cancelBackgroundWork];
        [m_View removeFromSuperview];
        m_View = nil;
    }
    [self unpinActivePreviewPath];

    m_File = _file;
    m_Data = std::make_shared<DataBackend>(m_File, _encoding);
    m_VerticalPositionInBytes = m_File->WindowPos();
    m_HighlightingLanguage =
        _language ? _language.value() : m_HighlightingSettings->Language(m_Data->FileName().native()).value_or("");

    self.mode = _mode;
    self.selectionInFile = CFRangeMake(-1, 0);

    [self willChangeValueForKey:@"encoding"];
    [self didChangeValueForKey:@"encoding"];

    m_Footer.highlightingLanguage = m_HighlightingLanguage;
    m_Footer.fileSize = m_File->FileSize();
    m_Footer.encoding = m_Data->Encoding();
    m_Footer.wrapLines = m_WrapWords;
}

- (void)detachFromFile
{
    dispatch_assert_main_queue();

    [self cancelPendingWindowMoves];
    if( m_PreviewExtractTicket )
        m_PreviewExtractTicket->fetch_add(1, std::memory_order_acq_rel);
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        [archive_view cancelInspection];
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) )
        [table_view cancelBackgroundWork];
    [m_View removeFromSuperview];
    m_View = nil;
    m_Data = nullptr;
    m_File = nullptr;
    m_SearchHighlightRanges.clear();
    [self unpinActivePreviewPath];
}

- (void)releasePreviewForUnmountingMount:(std::string_view)_mount_path
{
    dispatch_assert_main_queue();
    if( !m_File || !m_File->File() || !m_File->File()->Host() || !m_File->File()->Host()->IsNativeFS() )
        return;
    const char *raw_path = m_File->File()->Path();
    if( raw_path == nullptr || !nc::viewer::IsPathUnderMount(raw_path, _mount_path) )
        return;
    if( m_PreviewExtractTicket )
        m_PreviewExtractTicket->fetch_add(1, std::memory_order_acq_rel);
    if( auto *preview_view = nc::objc_cast<NCViewerPreviewModeView>(m_View) )
        [preview_view releasePreviewForUnmount];
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        [archive_view cancelInspection];
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) )
        [table_view cancelBackgroundWork];
}

- (bool)isAtTheEnd
{
    return m_View != nil && [m_View respondsToSelector:@selector(isAtTheEnd)] && [m_View isAtTheEnd];
}

- (void)replaceFile:(std::shared_ptr<nc::vfs::FileWindow>)_file
{
    [self replaceFile:std::move(_file) targetMode:std::nullopt];
}

- (void)replaceFile:(std::shared_ptr<nc::vfs::FileWindow>)_file
         targetMode:(std::optional<nc::viewer::ViewMode>)_target_mode
{
    using namespace nc::viewer;
    const bool switching_mode = _target_mode.has_value() && (m_View == nil || *_target_mode != self.mode);
    const uint64_t current_position = self.verticalPositionInBytes;
    const bool attach_to_bottom = !switching_mode && m_Config->GetBool(g_ConfigStickToBottomOnRefresh) &&
                                  [m_View respondsToSelector:@selector(isAtTheEnd)] && [m_View isAtTheEnd];

    [self cancelPendingWindowMoves];
    if( m_PreviewExtractTicket )
        m_PreviewExtractTicket->fetch_add(1, std::memory_order_acq_rel);
    if( auto *preview_view = nc::objc_cast<NCViewerPreviewModeView>(m_View) )
        [preview_view releasePreviewForUnmount];
    [self unpinActivePreviewPath];

    const auto encoding = m_Data ? m_Data->Encoding() : nc::utility::Encoding::ENCODING_UTF8;
    m_File = _file;
    m_Data = std::make_shared<DataBackend>(m_File, encoding);
    m_Footer.fileSize = m_File->FileSize();

    if( switching_mode ) {
        self.mode = *_target_mode;
        return;
    }

    if( [m_View respondsToSelector:@selector(attachToNewBackend:)] ) {
        [m_View attachToNewBackend:m_Data];

        const uint64_t new_position =
            attach_to_bottom ? m_Data->FileSize() : std::min(current_position, m_Data->FileSize());

        if( [m_View respondsToSelector:@selector(scrollToGlobalBytesOffset:)] )
            [m_View scrollToGlobalBytesOffset:new_position];
    }
    else if( auto *preview_view = nc::objc_cast<NCViewerPreviewModeView>(m_View) ) {
        [self requestPreviewPathForView:preview_view];
    }
    else if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) ) {
        [archive_view attachToNewFile:m_File];
    }
    else if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) ) {
        [table_view attachToNewFile:m_File];
    }
}

- (nc::utility::Encoding)encoding
{
    if( m_Data )
        return m_Data->Encoding();
    return nc::utility::Encoding::ENCODING_UTF8; // ??
}

- (void)setEncoding:(nc::utility::Encoding)_encoding
{
    if( !m_Data || m_Data->Encoding() == _encoding )
        return; // nothing to do

    [self cancelPendingWindowMoves];
    [self willChangeValueForKey:@"encoding"];
    m_Data->SetEncoding(_encoding);
    [self didChangeValueForKey:@"encoding"];

    if( [m_View respondsToSelector:@selector(backendContentHasChanged)] )
        [m_View backendContentHasChanged];

    m_Footer.encoding = m_Data->Encoding();
}

- (bool)wordWrap
{
    return m_WrapWords;
}

- (void)setWordWrap:(bool)_wrapping
{
    if( m_WrapWords == _wrapping )
        return;

    [self willChangeValueForKey:@"wordWrap"];
    m_WrapWords = _wrapping;
    if( [m_View respondsToSelector:@selector(lineWrappingHasChanged)] ) {
        [m_View lineWrappingHasChanged];
    }
    [self didChangeValueForKey:@"wordWrap"];

    m_Footer.wrapLines = m_WrapWords;
}

- (nc::viewer::ViewMode)mode
{
    using namespace nc::viewer;
    if( [m_View isKindOfClass:NCViewerTextModeView.class] )
        return ViewMode::Text;
    if( [m_View isKindOfClass:NCViewerHexModeView.class] )
        return ViewMode::Hex;
    if( [m_View isKindOfClass:NCViewerPreviewModeView.class] )
        return ViewMode::Preview;
    if( [m_View isKindOfClass:NCViewerArchiveModeView.class] )
        return ViewMode::Archive;
    if( [m_View isKindOfClass:NCViewerTableModeView.class] )
        return ViewMode::Table;
    return ViewMode::Text;
}

- (void)setMode:(nc::viewer::ViewMode)_mode
{
    using namespace nc::viewer;
    if( !m_Data || !m_File ) {
        if( m_Footer.mode != self.mode )
            m_Footer.mode = self.mode;
        return;
    }
    if( _mode == ViewMode::Text && [m_View isKindOfClass:NCViewerTextModeView.class] )
        return;
    if( _mode == ViewMode::Hex && [m_View isKindOfClass:NCViewerHexModeView.class] )
        return;
    if( _mode == ViewMode::Preview && [m_View isKindOfClass:NCViewerPreviewModeView.class] )
        return;
    if( _mode == ViewMode::Archive && [m_View isKindOfClass:NCViewerArchiveModeView.class] )
        return;
    if( _mode == ViewMode::Table && [m_View isKindOfClass:NCViewerTableModeView.class] )
        return;

    NSResponder *const current_fr = self.window ? self.window.firstResponder : nil;
    const auto is_first_responder =
        m_View && current_fr != nil &&
        (current_fr == m_View || current_fr == self.keyboardResponder ||
         (nc::objc_cast<NSView>(current_fr) != nil && [static_cast<NSView *>(current_fr) isDescendantOf:m_View]));
    const auto previous_offset = static_cast<int64_t>(m_VerticalPositionInBytes);

    [self cancelPendingWindowMoves];

    if( m_PreviewExtractTicket )
        m_PreviewExtractTicket->fetch_add(1, std::memory_order_acq_rel);

    [self willChangeValueForKey:@"mode"];

    if( m_View ) {
        if( [m_View isKindOfClass:NCViewerPreviewModeView.class] && _mode != ViewMode::Preview )
            [self unpinActivePreviewPath];
        if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
            [archive_view cancelInspection];
        if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) )
            [table_view cancelBackgroundWork];
        [m_View removeFromSuperview];
    }

    if( _mode == ViewMode::Text ) {
        auto view = [[NCViewerTextModeView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
                                                        backend:m_Data
                                                          theme:*m_Theme
                                           highlightingSettings:*m_HighlightingSettings
                                             enableHighlighting:m_Config->GetBool(g_ConfigEnableSyntaxHighlighting)];
        view.delegate = self;
        if( !m_WrapWords )
            [view lineWrappingHasChanged];
        [self addFillingSubview:view];
        m_View = view;
    }
    if( _mode == ViewMode::Hex ) {
        // Apply preferences before installing the delegate, and use the actual viewport
        // so restoring the file position below doesn't seek for a placeholder size.
        const auto size = self.bounds.size;
        const auto frame = NSMakeRect(0., 0., size.width, std::max<CGFloat>(0., size.height - g_ViewerFooterHeight));
        auto view = [[NCViewerHexModeView alloc] initWithFrame:frame backend:m_Data theme:*m_Theme];
        view.bytesPerRowMode = m_HexBytesPerRowMode;
        view.inspectorVisible = m_HexInspectorVisible;
        view.delegate = self;
        [self addFillingSubview:view];
        m_View = view;
    }
    if( _mode == ViewMode::Preview ) {
        if( m_SearchView != nil )
            m_SearchView.hidden = true;
        const std::filesystem::path immediate_path = [self immediatePreviewPath];
        std::string hazard_list = "pdf";
        if( m_Config != nullptr && m_Config->Has(g_ConfigQuickLookHazardousExtensionsList) )
            hazard_list = m_Config->GetString(g_ConfigQuickLookHazardousExtensionsList);
        auto view = [[NCViewerPreviewModeView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
                                                              path:immediate_path
                                                             theme:*m_Theme
                                           hazardousExtensionsList:hazard_list];
        [self addFillingSubview:view];
        m_View = view;
        if( immediate_path.empty() )
            [self requestPreviewPathForView:view];
    }
    if( _mode == ViewMode::Archive ) {
        auto view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
                                                              file:m_File
                                                             theme:*m_Theme];
        __weak NCViewerView *const weak_self = self;
        view.onRequestModeSwitch = ^(ViewMode _target_mode) {
          if( NCViewerView *const me = weak_self ) {
              if( me->m_OnRequestModeSwitch )
                  me->m_OnRequestModeSwitch(_target_mode);
              else
                  me.mode = _target_mode;
          }
        };
        view.onInspectionStateChanged = ^{
          if( NCViewerView *const me = weak_self ) {
              if( me->m_OnArchiveStateChanged )
                  me->m_OnArchiveStateChanged();
          }
        };
        [self addFillingSubview:view];
        m_View = view;
    }
    if( _mode == ViewMode::Table ) {
        auto view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100) file:m_File theme:*m_Theme];
        [self addFillingSubview:view];
        m_View = view;
        __weak NCViewerView *const weak_self = self;
        view.onRequestModeSwitch = ^(ViewMode _target_mode) {
          if( NCViewerView *const me = weak_self ) {
              if( me->m_OnRequestModeSwitch )
                  me->m_OnRequestModeSwitch(_target_mode);
              else
                  me.mode = _target_mode;
          }
        };
        view.onFooterPositionChanged = ^(NSString *_position) {
          if( NCViewerView *const me = weak_self; me != nil && me.mode == ViewMode::Table )
              me->m_Footer.filePosition = _position ?: @"";
        };
        view.onSearchResultsChanged = ^(
            size_t current_index, size_t total_matches, bool capped, bool invalid_regex, NSString *error_message) {
          if( NCViewerView *const me = weak_self; me != nil && me.mode == ViewMode::Table ) {
              if( me->m_OnTableSearchResultsChanged )
                  me->m_OnTableSearchResultsChanged(current_index, total_matches, capped, invalid_regex, error_message);
          }
        };
    }

    if( [m_View respondsToSelector:@selector(scrollToGlobalBytesOffset:)] )
        [m_View scrollToGlobalBytesOffset:previous_offset];
    if( [m_View isKindOfClass:NCViewerHexModeView.class] )
        [m_View selectionHasChanged];

    if( [m_View respondsToSelector:@selector(setHighlightingLanguage:)] )
        [m_View setHighlightingLanguage:m_HighlightingLanguage];

    if( !m_SearchHighlightRanges.empty() && [m_View respondsToSelector:@selector(setSearchHighlightRanges:)] )
        [m_View setSearchHighlightRanges:m_SearchHighlightRanges];

    [self didChangeValueForKey:@"mode"];

    if( is_first_responder )
        [self.window makeFirstResponder:self.keyboardResponder];

    [m_View setFocusRingType:self.focusRingType];
    m_Footer.mode = _mode;
    m_Footer.hexBytesPerRowMode = m_HexBytesPerRowMode;
    m_Footer.hexInspectorVisible = m_HexInspectorVisible;
}

- (void)addFillingSubview:(NSView *)_view
{
    [self addSubview:_view positioned:NSWindowBelow relativeTo:nil];

    NSDictionary *views = NSDictionaryOfVariableBindings(_view, m_Footer);
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(==0)-[_view]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(==0)-[_view]-(==0)-[m_Footer]"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
}

- (std::filesystem::path)immediatePreviewPath
{
    if( !m_File || !m_File->File() || !m_File->File()->Host() )
        return {};
    if( m_File->File()->Host()->IsNativeFS() )
        return m_File->File()->Path();
    if( m_PinnedPreviewPath )
        return *m_PinnedPreviewPath;
    return {};
}

- (void)requestPreviewPathForView:(NCViewerPreviewModeView *)_preview_view
{
    dispatch_assert_main_queue();
    if( _preview_view == nil || !m_File || !m_File->File() || !m_File->File()->Host() )
        return;

    if( m_File->File()->Host()->IsNativeFS() ) {
        [_preview_view attachToNewFilepath:m_File->File()->Path()];
        return;
    }
    if( m_PinnedPreviewPath ) {
        [_preview_view attachToNewFilepath:*m_PinnedPreviewPath];
        return;
    }
    const auto cache = [self ensurePreviewCache];
    if( !cache ) {
        [_preview_view attachToNewFilepath:{}];
        return;
    }

    if( m_File->FileSize() > cache->MaxSize() ) {
        [_preview_view showStatusMessage:nc::viewer::localizable::PreviewTooLargeStatus()];
        return;
    }

    [_preview_view showStatusMessage:nc::viewer::localizable::PreviewPreparingStatus()];
    const uint64_t ticket = m_PreviewExtractTicket->fetch_add(1, std::memory_order_acq_rel) + 1;
    const auto ticket_ref = m_PreviewExtractTicket;
    const std::string vfs_path = m_File->File()->Path();
    const VFSHostPtr host = m_File->File()->Host();
    __weak NCViewerView *const weak_self = self;
    __weak NCViewerPreviewModeView *const weak_preview = _preview_view;

    dispatch_async(
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
        [weak_self, weak_preview, ticket_ref, ticket, vfs_path, host, cache] {
            const auto is_cancelled = [&] { return ticket != ticket_ref->load(std::memory_order_acquire); };
            if( is_cancelled() )
                return;

            auto extracted = cache->FetchItem(vfs_path, *host, is_cancelled);
            if( !extracted ) {
                if( !is_cancelled() ) {
                    dispatch_to_main_queue([weak_self, weak_preview, ticket_ref, ticket] {
                        NCViewerView *const me = weak_self;
                        if( me == nil || ticket != ticket_ref->load(std::memory_order_acquire) )
                            return;
                        if( NCViewerPreviewModeView *const pv = weak_preview; pv != nil && me->m_View == pv ) {
                            [pv showStatusMessage:nc::viewer::localizable::PreviewPrepareFailedStatus()];
                        }
                    });
                }
                return;
            }

            if( is_cancelled() )
                return;

            dispatch_to_main_queue(
                [weak_self, weak_preview, ticket_ref, ticket, cache, path = std::move(*extracted)]() mutable {
                    NCViewerView *const me = weak_self;
                    if( me == nil || ticket != ticket_ref->load(std::memory_order_acquire) ||
                        me->m_PreviewCache != cache )
                        return;
                    // Pin the replacement before updating the view, then unpin the old path.
                    cache->PinPath(path);
                    const auto old_path = std::exchange(me->m_PinnedPreviewPath, path);
                    if( NCViewerPreviewModeView *const pv = weak_preview; pv != nil && me->m_View == pv )
                        [pv attachToNewFilepath:path];
                    if( old_path && *old_path != path )
                        cache->UnpinPath(*old_path);
                });
        });
}

- (void)setFocusRingType:(NSFocusRingType)focusRingType
{
    if( self.focusRingType == focusRingType )
        return;
    [super setFocusRingType:focusRingType];
    [m_View setFocusRingType:focusRingType];
}

- (void)scrollToSelection
{
    if( m_SelectionInFile.location >= 0 ) {
        if( [m_View respondsToSelector:@selector(scrollToGlobalBytesOffset:)] ) {
            [m_View scrollToGlobalBytesOffset:m_SelectionInFile.location];
        }
    }
}

- (void)setSearchHighlightRanges:(std::vector<CFRange>)_ranges
{
    m_SearchHighlightRanges = std::move(_ranges);
    if( [m_View respondsToSelector:@selector(setSearchHighlightRanges:)] )
        [m_View setSearchHighlightRanges:m_SearchHighlightRanges];
}

- (size_t)setArchiveFilterQuery:(NSString *)_query
{
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) ) {
        [archive_view setFilterQuery:_query];
        return archive_view.filteredMatchCount;
    }
    return 0;
}

- (bool)isArchiveLoading
{
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        return archive_view.isLoading;
    return false;
}

- (bool)isArchiveFiltering
{
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        return archive_view.isFiltering;
    return false;
}

- (bool)isArchiveTruncated
{
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        return archive_view.isTruncated;
    return false;
}

- (nc::vfs::ArchiveInspectionStatus)archiveInspectionStatus
{
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        return archive_view.status;
    return nc::vfs::ArchiveInspectionStatus::NotAnArchive;
}

- (size_t)archiveFilteredMatchCount
{
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        return archive_view.filteredMatchCount;
    return 0;
}

- (size_t)archiveEntryCount
{
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        return archive_view.entryCount;
    return 0;
}

- (void)scrollTableToRow:(uint64_t)_display_row
{
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) )
        [table_view scrollToRow:_display_row];
}

- (void)setTableSearchQuery:(NSString *)_query
              caseSensitive:(bool)_case_sensitive
                    isRegex:(bool)_is_regex
                 completion:(void (^)(size_t, size_t, bool, bool, NSString *))_completion
{
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) ) {
        [table_view setSearchQuery:_query caseSensitive:_case_sensitive isRegex:_is_regex completion:_completion];
        return;
    }
    if( _completion )
        _completion(0, 0, false, false, nil);
}

- (void)navigateTableSearchMatchForward:(bool)_forward completion:(void (^)(size_t, size_t, bool))_completion
{
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) ) {
        [table_view navigateSearchMatchForward:_forward completion:_completion];
        return;
    }
    if( _completion )
        _completion(0, 0, false);
}

- (void)clearTableSearch
{
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) )
        [table_view clearSearch];
}

- (uint64_t)verticalPositionInBytes
{
    // should always be = uint64_t(m_ViewImpl->GetOffsetWithinWindow()) + m_File->WindowPos()
    return m_VerticalPositionInBytes;
}

- (void)setVerticalPositionInBytes:(uint64_t)_pos
{
    if( _pos == m_VerticalPositionInBytes )
        return;

    if( [m_View respondsToSelector:@selector(scrollToGlobalBytesOffset:)] )
        [m_View scrollToGlobalBytesOffset:static_cast<int64_t>(_pos)];
}

- (void)scrollToVerticalPosition:(double)_p
{
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) ) {
        [table_view scrollToVerticalFraction:_p];
        return;
    }
    if( [m_View respondsToSelector:@selector(scrollToGlobalBytesOffset:)] ) {
        const auto offset = int64_t(double(m_File->FileSize()) * _p);
        [m_View scrollToGlobalBytesOffset:offset];
    }
}

// searching for selected UniChars in file window if there's any overlapping of
// selected bytes in file on current window position
// this method should be called on any file window movement
- (void)UpdateSelectionRange
{
    if( !m_Data )
        return;

    if( m_SelectionInFile.location < 0 || m_SelectionInFile.length < 1 ) {
        m_SelectionInWindow = CFRangeMake(-1, 0);
        m_SelectionInWindowUnichars = CFRangeMake(-1, 0);
        return;
    }

    uint64_t window_pos = m_File->WindowPos();
    uint64_t window_size = m_File->WindowSize();

    uint64_t start = m_SelectionInFile.location;
    uint64_t end = start + m_SelectionInFile.length;

    end = std::min(end, window_pos + window_size);
    start = std::max(start, window_pos);

    if( start >= end ) {
        m_SelectionInWindow = CFRangeMake(-1, 0);
        m_SelectionInWindowUnichars = CFRangeMake(-1, 0);
        return;
    }

    m_SelectionInWindow = CFRangeMake(start - window_pos, end - start);

    // A raw selection can contain only continuation bytes. Both endpoints may be at the
    // end of the decoded indices, while the byte selection is still valid.
    const auto *const first = m_Data->UniCharToByteIndeces();
    const auto *const last = first + m_Data->UniCharsSize();
    const auto *const offset = std::lower_bound(first, last, start - window_pos);
    const auto *const tail = std::lower_bound(offset, last, end - window_pos);
    m_SelectionInWindowUnichars = CFRangeMake(offset - first, tail - offset);
}

- (CFRange)selectionInFile
{
    return m_SelectionInFile;
}

- (void)setSelectionInFile:(CFRange)_selection
{
    if( !m_Data )
        return;

    if( _selection.location == m_SelectionInFile.location && _selection.length == m_SelectionInFile.length )
        return;

    if( _selection.location < 0 ) {
        m_SelectionInFile = CFRangeMake(-1, 0);
        m_SelectionInWindow = CFRangeMake(-1, 0);
        m_SelectionInWindowUnichars = CFRangeMake(-1, 0);
    }
    else {
        if( _selection.location + _selection.length > static_cast<long>(m_File->FileSize()) ) {
            if( _selection.location > static_cast<long>(m_File->FileSize()) ) {
                self.selectionInFile = CFRangeMake(-1, 0); // irrecoverable
                return;
            }
            _selection.length = m_File->FileSize() - _selection.location;
            if( _selection.length == 0 ) {
                self.selectionInFile = CFRangeMake(-1, 0); // irrecoverable
                return;
            }
        }

        m_SelectionInFile = _selection;
        [self UpdateSelectionRange];
    }

    if( [m_View respondsToSelector:@selector(selectionHasChanged)] )
        [m_View selectionHasChanged];

    [self setNeedsDisplay];
}

- (void)copy:(id) [[maybe_unused]] _sender
{
    if( auto *hex_view = nc::objc_cast<NCViewerHexModeView>(m_View) ) {
        [hex_view copy:_sender];
        return;
    }
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) ) {
        [archive_view copy:_sender];
        return;
    }
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) ) {
        [table_view copy:_sender];
        return;
    }
    if( !m_Data )
        return;

    [self UpdateSelectionRange];
    if( m_SelectionInWindowUnichars.location >= 0 && m_SelectionInWindowUnichars.length > 0 ) {
        NSString *str = [[NSString alloc] initWithCharacters:m_Data->UniChars() + m_SelectionInWindowUnichars.location
                                                      length:m_SelectionInWindowUnichars.length];
        NSPasteboard *pasteBoard = NSPasteboard.generalPasteboard;
        [pasteBoard clearContents];
        [pasteBoard setString:str forType:NSPasteboardTypeString];
    }
}

- (void)selectAll:(id) [[maybe_unused]] _sender
{
    if( !m_Data )
        return;

    self.selectionInFile = CFRangeMake(0, m_File->FileSize());
}

- (void)deselectAll:(id) [[maybe_unused]] _sender
{
    self.selectionInFile = CFRangeMake(-1, 0);
}

- (void)setVerticalPositionPercentage:(double)_percentage
{
    if( _percentage != m_VerticalPositionPercentage ) {
        [self willChangeValueForKey:@"verticalPositionPercentage"];
        m_VerticalPositionPercentage = _percentage;
        [self didChangeValueForKey:@"verticalPositionPercentage"];
    }
}

- (void)setVerticalPositionInBytesFromImpl:(int64_t)_position
{
    if( _position != static_cast<int64_t>(m_VerticalPositionInBytes) ) {
        [self willChangeValueForKey:@"verticalPositionInBytes"];
        m_VerticalPositionInBytes = _position;
        [self didChangeValueForKey:@"verticalPositionInBytes"];
    }
}

- (void)cancelPendingWindowMoves
{
    ++m_WindowMoveGeneration;
    m_HasPendingWindowMove = false;
    void (^dropped)(std::expected<void, nc::Error>) = m_PendingWindowMoveCompletion;
    m_PendingWindowMoveCompletion = nil;
    if( dropped )
        dropped(std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED}));
}

- (void)dispatchAsyncBackendWindowMovementAt:(int64_t)_position
                                  completion:(void (^)(std::expected<void, nc::Error>))_completion
{
    dispatch_assert_main_queue();
    if( !m_Data || !m_File ) {
        [self cancelPendingWindowMoves];
        if( _completion )
            _completion(std::unexpected(nc::Error{nc::Error::POSIX, EINVAL}));
        return;
    }

    // Always invalidate any earlier in-flight or queued move so superseded completions can never
    // mutate m_Data out from under the current view state.
    ++m_WindowMoveGeneration;
    m_HasPendingWindowMove = false;
    void (^displaced)(std::expected<void, nc::Error>) = m_PendingWindowMoveCompletion;
    m_PendingWindowMoveCompletion = nil;
    if( displaced )
        displaced(std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED}));

    if( m_File->WindowPos() == static_cast<size_t>(_position) ) {
        if( _completion )
            _completion({});
        return;
    }
    if( !m_File->File() || m_File->File()->GetReadParadigm() != VFSFile::ReadParadigm::Random ) {
        const auto rc = [self moveBackendWindowSyncAt:_position notifyView:false];
        if( _completion )
            _completion(rc);
        return;
    }
    if( m_WindowMoveInFlight ) {
        m_HasPendingWindowMove = true;
        m_PendingWindowMovePos = _position;
        m_PendingWindowMoveCompletion = [_completion copy];
        return;
    }

    m_WindowMoveInFlight = true;
    const uint64_t gen = m_WindowMoveGeneration;
    const auto backend = m_Data;
    const auto file = m_File->File();
    const size_t window_size = m_File->WindowSize();
    const auto encoding = m_Data->Encoding();
    void (^completion_copy)(std::expected<void, nc::Error>) = [_completion copy];
    __weak NCViewerView *const weak_self = self;

    dispatch_async(
        m_WindowMoveQueue, [weak_self, file, window_size, encoding, gen, _position, backend, completion_copy] {
            auto prepared =
                nc::viewer::DataBackend::PrepareWindow(file, window_size, static_cast<uint64_t>(_position), encoding);
            dispatch_to_main_queue(
                [weak_self, backend, gen, completion_copy, prepared = std::move(prepared)]() mutable {
                    NCViewerView *const me = weak_self;
                    if( me == nil ) {
                        if( completion_copy )
                            completion_copy(std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED}));
                        return;
                    }

                    std::expected<void, nc::Error> result = std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
                    bool committed = false;
                    if( gen == me->m_WindowMoveGeneration && backend == me->m_Data ) {
                        if( prepared ) {
                            if( me->m_Data->CommitPreparedWindow(std::move(*prepared)) ) {
                                [me UpdateSelectionRange];
                                committed = true;
                                result = {};
                            }
                            else {
                                result = std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
                            }
                        }
                        else {
                            result = std::unexpected(prepared.error());
                        }
                    }

                    // Keep m_WindowMoveInFlight true across completion + KVO so re-entrant moves queue cleanly
                    // and KVO observers always see the rebuilt view frame.
                    if( completion_copy )
                        completion_copy(result);

                    if( committed ) {
                        // Notify observers (search highlight refresh) even when percentage is numerically unchanged.
                        [me willChangeValueForKey:@"verticalPositionPercentage"];
                        [me didChangeValueForKey:@"verticalPositionPercentage"];
                    }

                    me->m_WindowMoveInFlight = false;
                    if( me->m_HasPendingWindowMove ) {
                        const int64_t next_pos = me->m_PendingWindowMovePos;
                        void (^next_completion)(std::expected<void, nc::Error>) = me->m_PendingWindowMoveCompletion;
                        me->m_HasPendingWindowMove = false;
                        me->m_PendingWindowMoveCompletion = nil;
                        [me dispatchAsyncBackendWindowMovementAt:next_pos completion:next_completion];
                    }
                });
        });
}

- (void)textModeView:(NCViewerTextModeView *) [[maybe_unused]] _view
    requestsAsyncBackendWindowMovementAt:(int64_t)_position
                              completion:(void (^)(std::expected<void, nc::Error>))_completion
{
    [self dispatchAsyncBackendWindowMovementAt:_position completion:_completion];
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
    requestsAsyncBackendWindowMovementAt:(int64_t)_position
                              completion:(void (^)(std::expected<void, nc::Error>))_completion
{
    [self dispatchAsyncBackendWindowMovementAt:_position completion:_completion];
}

- (std::expected<void, nc::Error>)textModeView:(NCViewerTextModeView *) [[maybe_unused]] _view
           requestsSyncBackendWindowMovementAt:(int64_t)_position
{
    return [self moveBackendWindowSyncAt:_position notifyView:false];
}

- (std::expected<void, nc::Error>)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
          requestsSyncBackendWindowMovementAt:(int64_t)_position
{
    return [self moveBackendWindowSyncAt:_position notifyView:false];
}

- (std::expected<void, nc::Error>)moveBackendWindowSyncAt:(int64_t)_position notifyView:(bool)_notify_view
{
    [self cancelPendingWindowMoves];
    const auto rc = m_Data->MoveWindowSync(_position);
    if( rc ) {
        [self UpdateSelectionRange];
        if( _notify_view ) {
            if( [m_View respondsToSelector:@selector(backendContentHasChanged)] )
                [m_View backendContentHasChanged];
        }
    }
    return rc;
}

- (void)textModeView:(NCViewerTextModeView *) [[maybe_unused]] _view
    didScrollAtGlobalBytePosition:(int64_t)_position
             withScrollerPosition:(double)_scroller_position
{
    [self setVerticalPositionInBytesFromImpl:_position];
    [self setVerticalPositionPercentage:_scroller_position];
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
    didScrollAtGlobalBytePosition:(int64_t)_position
             withScrollerPosition:(double)_scroller_position
{
    [self setVerticalPositionInBytesFromImpl:_position];
    [self setVerticalPositionPercentage:_scroller_position];
}

- (CFRange)textModeViewProvideSelection:(NCViewerTextModeView *) [[maybe_unused]] _view
{
    return [self selectionInFile];
}

- (CFRange)hexModeViewProvideSelection:(NCViewerHexModeView *) [[maybe_unused]] _view
{
    return [self selectionInFile];
}

- (void)textModeView:(NCViewerTextModeView *) [[maybe_unused]] _view setSelection:(CFRange)_selection
{
    self.selectionInFile = _selection;
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view setSelection:(CFRange)_selection
{
    self.selectionInFile = _selection;
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
    didChangeBytesPerRowMode:(nc::viewer::HexBytesPerRowMode)_mode
{
    m_HexBytesPerRowMode = _mode;
    m_Footer.hexBytesPerRowMode = _mode;
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view didChangeInspectorVisible:(bool)_visible
{
    m_HexInspectorVisible = _visible;
    m_Footer.hexInspectorVisible = _visible;
}

- (nc::viewer::HexBytesPerRowMode)hexBytesPerRowMode
{
    return m_HexBytesPerRowMode;
}

- (void)setHexBytesPerRowMode:(nc::viewer::HexBytesPerRowMode)_mode
{
    if( m_HexBytesPerRowMode == _mode )
        return;
    m_HexBytesPerRowMode = _mode;
    if( auto *hex_view = nc::objc_cast<NCViewerHexModeView>(m_View) )
        hex_view.bytesPerRowMode = _mode;
    m_Footer.hexBytesPerRowMode = _mode;
}

- (bool)hexInspectorVisible
{
    return m_HexInspectorVisible;
}

- (void)setHexInspectorVisible:(bool)_visible
{
    if( m_HexInspectorVisible == _visible )
        return;
    m_HexInspectorVisible = _visible;
    if( auto *hex_view = nc::objc_cast<NCViewerHexModeView>(m_View) )
        hex_view.inspectorVisible = _visible;
    m_Footer.hexInspectorVisible = _visible;
}

- (bool)textModeViewProvideLineWrapping:(NCViewerTextModeView *) [[maybe_unused]] _view
{
    return m_WrapWords;
}

- (NSResponder *)keyboardResponder
{
    if( auto *archive_view = nc::objc_cast<NCViewerArchiveModeView>(m_View) )
        return archive_view.keyboardResponder;
    if( auto *table_view = nc::objc_cast<NCViewerTableModeView>(m_View) )
        return table_view.keyboardResponder;
    return m_View;
}

- (BOOL)performKeyEquivalent:(NSEvent *)_event
{
    if( NSResponder *responder = self.hotkeyDelegate ) {
        if( [responder performKeyEquivalent:_event] )
            return true;
    }
    return [super performKeyEquivalent:_event];
}

- (NCViewerFooter *)footer
{
    return m_Footer;
}

- (NCViewerSearchView *)searchView
{
    return m_SearchView;
}

- (std::string)language
{
    return m_HighlightingLanguage;
}

- (void)setLanguage:(std::string)_language
{
    if( m_HighlightingLanguage == _language ) {
        return;
    }
    m_HighlightingLanguage = _language;

    if( m_View && [m_View respondsToSelector:@selector(setHighlightingLanguage:)] ) {
        [m_View setHighlightingLanguage:m_HighlightingLanguage];
    }
    m_Footer.highlightingLanguage = m_HighlightingLanguage;
}

@end
