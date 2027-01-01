// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include "FileCollectorOverlay.h"
#include "QuickLookPanel.h"
#include "../DragReceiver.h"
#include "../DragSender.h"
#include "../FilesDraggingSource.h"
#include "../Helpers/FileCollectorStorage.h"
#include "../Helpers/FileCollectorWatcher.h"
#include "../Helpers/Pasteboard.h"
#include "../MainWindowFilePanelState.h"
#include "../PanelAux.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include <Base/CommonPaths.h>
#include <Base/UnorderedUtil.h>
#include <Base/dispatch_cpp.h>
#include <Base/mach_time.h>
#include <Config/Config.h>
#include <Config/Json.h>
#include <CUI/DestructiveButton.h>
#include <CUI/OverlayScrollView.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/Core/Alert.h>
#include <NimbleCommander/Core/ExternalTerminal.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include <NimbleCommander/GeneralUI/AskForPasswordWindowController.h>
#include <NimbleCommander/States/MainWindowController.h>
#include <Operations/Copying.h>
#include <Panel/PanelDataFilter.h>
#include <Panel/QuickSearch.h>
#include <Utility/ActionShortcut.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/ExtensionLowercaseComparison.h>
#include <Utility/ObjCpp.h>
#include <Utility/Pinyin.h>
#include <Utility/StringExtras.h>
#include <VFS/Native.h>
#include <VFS/VFSArchiveProxy.h>
#include <VFS/VFSListingInput.h>
#include <VFS/VFSPath.h>
#include <QuartzCore/QuartzCore.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <algorithm>
#include <ankerl/unordered_dense.h>
#include <array>
#include <atomic>
#include <cctype>
#include <cmath>
#include <numeric>
#include <optional>
#include <sys/dirent.h>
#include <sys/stat.h>
#include <unordered_map>

using namespace nc::panel;

namespace {

constexpr CGFloat kTabBarHeight = 32.0;
constexpr CGFloat kFooterBarHeight = 34.0;
constexpr CGFloat kRowHeight = 40.0;
constexpr CGFloat kDropCornerRadius = 8.0;
constexpr CGFloat kDragThresholdPt = 5.0;
constexpr size_t kLargeCollectionThreshold = 2000;
constexpr size_t kFastListingBatchThreshold = 256;
constexpr size_t kOpenItemsConfirmThreshold = 20;
constexpr NSTimeInterval kFilterDebounceSeconds = 0.03;
constexpr CGFloat kTabEdgeFadeWidth = 18.0;
constexpr CGFloat kTabScrollPadding = 16.0;
constexpr CGFloat kTabAutoScrollEdgeWidth = 26.0;
constexpr CGFloat kTabAutoScrollStepPt = 6.0;
constexpr CGFloat kTabWheelLineStepPt = 18.0;
constexpr CGFloat kTabOverflowButtonSize = 22.0;
constexpr CGFloat kTabOverflowSpacing = 2.0;
constexpr CGFloat kTabFixedTrailingChrome = 6.0 + 22.0 + 4.0 + 22.0 + kTabOverflowSpacing;

nc::utility::ActionShortcut NormalizeBackspaceShortcut(nc::utility::ActionShortcut _sc) noexcept
{
    if( _sc.unicode == 0x0008 ) // NSBackspaceCharacter -> NSDeleteCharacter
        _sc.unicode = 0x007F;
    return _sc;
}

std::vector<nc::utility::ActionShortcut>
ResolveActionShortcuts(std::string_view _action, std::string_view _default_pers, const nc::config::Config *_config)
{
    if( NCAppDelegate *const delegate = NCAppDelegate.me;
        delegate != nil && (_config == nullptr || _config == &delegate.globalConfig) ) {
        if( auto shortcuts = delegate.actionsShortcutsManager.ShortcutsFromAction(_action) )
            return *shortcuts;
        return {};
    }
    if( _config != nullptr ) {
        const auto overrides = _config->Get("hotkeyOverrides_v1");
        if( overrides.IsObject() ) {
            if( const auto it = overrides.FindMember(_action); it != overrides.MemberEnd() ) {
                std::vector<nc::utility::ActionShortcut> out;
                if( it->value.IsString() ) {
                    if( nc::utility::ActionShortcut sc{it->value.StringView()} )
                        out.push_back(sc);
                }
                else if( it->value.IsArray() ) {
                    for( const auto &entry : it->value ) {
                        if( entry.IsString() ) {
                            if( nc::utility::ActionShortcut sc{entry.StringView()} )
                                out.push_back(sc);
                        }
                    }
                }
                return out;
            }
        }
    }
    std::vector<nc::utility::ActionShortcut> out;
    if( nc::utility::ActionShortcut sc{_default_pers} )
        out.push_back(sc);
    return out;
}

bool MatchesActionShortcut(nc::utility::ActionShortcut _event_sc,
                           std::string_view _action,
                           std::string_view _default_pers,
                           const nc::config::Config *_config)
{
    if( !_event_sc )
        return false;
    const auto normalized_event = NormalizeBackspaceShortcut(_event_sc);
    const auto shortcuts = ResolveActionShortcuts(_action, _default_pers, _config);
    return std::ranges::any_of(shortcuts, [normalized_event](nc::utility::ActionShortcut _sc) {
        return NormalizeBackspaceShortcut(_sc) == normalized_event;
    });
}

std::string_view FilenameExtension(std::string_view _filename) noexcept
{
    const size_t dot = _filename.rfind('.');
    if( dot == std::string_view::npos || dot == 0 || dot + 1 >= _filename.size() )
        return {};
    return _filename.substr(dot + 1);
}

bool HasFilenameExtension(std::string_view _filename) noexcept
{
    return !FilenameExtension(_filename).empty();
}

bool IsArchiveFilename(std::string_view _filename, const nc::config::Config *_config) noexcept
{
    const auto ext = FilenameExtension(_filename);
    if( ext.empty() )
        return false;
    if( _config != nullptr && _config->Has("filePanel.general.archivesExtensionsWhitelist") ) {
        const nc::utility::ExtensionsLowercaseList archive_extensions(
            _config->GetString("filePanel.general.archivesExtensionsWhitelist"));
        return archive_extensions.contains(ext);
    }
    return nc::panel::IsExtensionInArchivesWhitelist(ext);
}

NSString *Loc(NSString *_key)
{
    return [NSBundle.mainBundle localizedStringForKey:_key value:@"" table:nil];
}

NSString *AbbreviateHomePath(const std::string &_path)
{
    const std::string &home = nc::base::CommonPaths::Home();
    if( !home.empty() ) {
        std::string home_no_slash = home;
        while( home_no_slash.size() > 1 && home_no_slash.back() == '/' )
            home_no_slash.pop_back();
        if( _path == home_no_slash || _path == home_no_slash + "/" )
            return @"~/";
        if( _path.starts_with(home_no_slash + "/") ) {
            const std::string shortened = "~" + _path.substr(home_no_slash.size());
            return [NSString stringWithUTF8StdString:shortened];
        }
    }
    return [NSString stringWithUTF8StdString:_path];
}

NSString *FormatItemSize(const CollectedItem &_item)
{
    if( _item.is_dir )
        return Loc(@"Folder");
    return ByteCountFormatter::Instance().ToNSString(_item.size, ByteCountFormatter::Adaptive6);
}

std::u16string FoldLower(const std::string &_utf8)
{
    NSString *const ns = [NSString stringWithUTF8StdString:_utf8];
    if( ns == nil || ns.length == 0 )
        return {};
    NSString *const folded = [ns lowercaseString];
    std::u16string out;
    out.resize(folded.length);
    [folded getCharacters:reinterpret_cast<unichar *>(out.data()) range:NSMakeRange(0, folded.length)];
    return out;
}

bool ContainsNonAscii(std::string_view _utf8) noexcept
{
    return std::ranges::any_of(_utf8, [](char _c) { return static_cast<unsigned char>(_c) >= 0x80; });
}

struct CompiledCollectorFilter {
    CompiledCollectorFilter(NSString *_query, nc::panel::data::TextualFilter::Where _where, bool _highlight)
        : fn_filter(MakeFilter(_query, _where, _highlight)),
          dir_filter(MakeFilter(_query,
                                _where == nc::panel::data::TextualFilter::Regex
                                    ? nc::panel::data::TextualFilter::Regex
                                    : nc::panel::data::TextualFilter::Anywhere,
                                false)),
          fn_prepared(fn_filter), dir_prepared(dir_filter), query_folded(FoldLower(_query.UTF8String ?: "")),
          try_pinyin(!query_folded.empty() && _where != nc::panel::data::TextualFilter::Regex &&
                     nc::utility::IsPinyinQuery(query_folded))
    {
    }
    CompiledCollectorFilter(const CompiledCollectorFilter &) = delete;
    CompiledCollectorFilter &operator=(const CompiledCollectorFilter &) = delete;

    static nc::panel::data::TextualFilter
    MakeFilter(NSString *_query, nc::panel::data::TextualFilter::Where _where, bool _highlight)
    {
        nc::panel::data::TextualFilter f;
        f.text = [_query copy];
        f.type = _where;
        f.ignore_dot_dot = false;
        f.clear_on_new_listing = false;
        f.hightlight_results = _highlight;
        return f;
    }

    nc::panel::data::TextualFilter fn_filter;
    nc::panel::data::TextualFilter dir_filter;
    nc::panel::data::PreparedTextualFilter fn_prepared;
    nc::panel::data::PreparedTextualFilter dir_prepared;
    std::u16string query_folded;
    bool try_pinyin = false;
};

bool MatchesPreservingPinyin(std::string_view _field, const std::u16string &_query_folded)
{
    if( !ContainsNonAscii(_field) )
        return false;
    const std::u16string folded = FoldLower(std::string{_field});
    if( folded.contains(_query_folded) )
        return true;
    const std::u16string py = nc::utility::PinyinInitialsPreservingNonIdeographs(folded);
    return py.contains(_query_folded);
}

bool MatchesFilter(
    const CollectedItem &_item,
    const CompiledCollectorFilter &_filter,
    ankerl::unordered_dense::map<std::string_view, bool, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>
        *_dir_cache = nullptr)
{
    nc::panel::data::QuickSearchHighlight hl;
    if( _filter.fn_prepared.IsValidName(_item.filename, HasFilenameExtension(_item.filename), hl) )
        return true;
    if( _filter.try_pinyin && MatchesPreservingPinyin(_item.filename, _filter.query_folded) )
        return true;

    if( _dir_cache != nullptr ) {
        if( const auto it = _dir_cache->find(_item.directory); it != _dir_cache->end() )
            return it->second;
    }
    bool dir_match = _filter.dir_prepared.IsValidName(_item.directory, false, hl);
    if( !dir_match && _filter.try_pinyin )
        dir_match = MatchesPreservingPinyin(_item.directory, _filter.query_folded);
    if( _dir_cache != nullptr )
        _dir_cache->emplace(_item.directory, dir_match);
    return dir_match;
}

std::string LowercaseExtension(std::string_view _filename)
{
    const size_t dot = _filename.rfind('.');
    if( dot == std::string_view::npos || dot == 0 || dot + 1 >= _filename.size() )
        return {};
    std::string ext{_filename.substr(dot + 1)};
    for( char &c : ext )
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return ext;
}

bool IsPackageExtension(std::string_view _ext_lower) noexcept
{
    static constexpr std::array<std::string_view, 14> kPackageExts = {"app",
                                                                      "bundle",
                                                                      "framework",
                                                                      "pkg",
                                                                      "prefpane",
                                                                      "appex",
                                                                      "plugin",
                                                                      "qlgenerator",
                                                                      "xcodeproj",
                                                                      "xcworkspace",
                                                                      "rtfd",
                                                                      "pages",
                                                                      "numbers",
                                                                      "key"};
    return std::ranges::find(kPackageExts, _ext_lower) != kPackageExts.end();
}

NSImage *
IconForCollectedItem(const CollectedItem &_item, NSCache<NSString *, NSImage *> *_cache, bool _badge_overlay = true)
{
    const std::string ext_lower = LowercaseExtension(_item.filename);
    const bool is_package = IsPackageExtension(ext_lower);
    NSString *key = nil;
    if( _item.is_dir && !is_package )
        key = @"dir:__folder__";
    else if( is_package )
        key = [NSString stringWithFormat:@"pkg:%s", _item.path.c_str()];
    else if( !ext_lower.empty() )
        key = [NSString stringWithFormat:@"ext:%s", ext_lower.c_str()];
    else
        key = @"ext:__none__";

    NSImage *base = [_cache objectForKey:key];
    if( base == nil ) {
        if( is_package && _item.status == CollectedItemStatus::Valid ) {
            NSString *const ns_path = [NSString stringWithUTF8StdString:_item.path];
            if( ns_path != nil )
                base = [NSWorkspace.sharedWorkspace iconForFile:ns_path];
        }
        else if( _item.is_dir ) {
            base = [NSWorkspace.sharedWorkspace iconForContentType:UTTypeFolder];
        }
        else {
            if( !ext_lower.empty() ) {
                NSString *const ns_ext = [NSString stringWithUTF8StdString:ext_lower];
                if( UTType *const ut = [UTType typeWithFilenameExtension:ns_ext] )
                    base = [NSWorkspace.sharedWorkspace iconForContentType:ut];
            }
            if( base == nil )
                base = [NSWorkspace.sharedWorkspace iconForContentType:UTTypeItem];
        }
        if( base != nil ) {
            base = [base copy];
            base.size = NSMakeSize(24, 24);
            [_cache setObject:base forKey:key];
        }
    }

    if( !_badge_overlay || _item.status == CollectedItemStatus::Valid || _item.status == CollectedItemStatus::Unknown ||
        base == nil )
        return base;

    const bool is_unmounted = (_item.status == CollectedItemStatus::Unmounted);
    NSString *const badged_key = [key stringByAppendingString:(is_unmounted ? @"#unmounted" : @"#missing")];
    if( NSImage *const cached_badged = [_cache objectForKey:badged_key] )
        return cached_badged;

    NSString *const symbol_name = is_unmounted ? @"eject.circle.fill" : @"exclamationmark.circle.fill";
    NSColor *const badge_color = is_unmounted ? NSColor.systemOrangeColor : NSColor.systemRedColor;

    NSImage *const badged = [NSImage
         imageWithSize:NSMakeSize(24, 24)
               flipped:NO
        drawingHandler:^BOOL(NSRect _rect) {
          [base drawInRect:_rect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.45];
          NSImageSymbolConfiguration *const cfg =
              [NSImageSymbolConfiguration configurationWithPointSize:10.5 weight:NSFontWeightBold];
          NSImage *const badge = [[NSImage imageWithSystemSymbolName:symbol_name
                                            accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
          if( badge != nil ) {
              const NSRect dot_bg = NSMakeRect(12.5, 0.5, 11.0, 11.0);
              [NSColor.whiteColor setFill];
              [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(dot_bg, 0.5, 0.5)] fill];
              NSImage *const tinted =
                  [badge imageWithSymbolConfiguration:[NSImageSymbolConfiguration
                                                          configurationWithHierarchicalColor:badge_color]];
              [tinted drawInRect:dot_bg fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
          }
          return YES;
        }];
    if( badged != nil )
        [_cache setObject:badged forKey:badged_key];
    return badged;
}

std::vector<CollectedItemInput> ExtractNativeItemsFromPasteboard(NSPasteboard *_pb, size_t *_non_native_count)
{
    std::vector<CollectedItemInput> items;
    if( _pb == nil )
        return items;
    static NSArray *const classes = @[NSURL.class];
    static NSDictionary *const opts = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    NSArray<NSURL *> *const urls = [_pb readObjectsForClasses:classes options:opts];
    items.reserve(urls.count);
    for( NSURL *const url in urls ) {
        if( url.isFileURL && url.path.length > 0 ) {
            if( const char *fs = url.path.fileSystemRepresentation ) {
                items.push_back(CollectedItemInput{
                    .path = std::string{fs},
                    .is_dir = false,
                    .size = 0,
                    .status = CollectedItemStatus::Unknown,
                });
            }
        }
        else if( _non_native_count != nullptr ) {
            ++(*_non_native_count);
        }
    }
    return items;
}

std::vector<CollectedItemInput> ExtractNativeItemsFromDraggingInfo(id<NSDraggingInfo> _info, size_t *_non_native_count)
{
    if( const auto src = nc::objc_cast<FilesDraggingSource>(_info.draggingSource) ) {
        std::vector<CollectedItemInput> items;
        items.reserve(src.items.size());
        for( const auto &item : src.items ) {
            if( item.IsDotDot() )
                continue;
            if( item.Host()->IsNativeFS() ) {
                items.push_back(CollectedItemInput{
                    .path = item.Path(),
                    .is_dir = item.IsDir(),
                    .size = (!item.IsDir() && item.HasSize()) ? item.Size() : 0,
                    .status = CollectedItemStatus::Valid,
                });
            }
            else if( _non_native_count != nullptr ) {
                ++(*_non_native_count);
            }
        }
        return items;
    }
    return ExtractNativeItemsFromPasteboard(_info.draggingPasteboard, _non_native_count);
}

std::vector<VFSListingItem> BuildUnifiedListingItemsFromTab(const CollectionTab &_tab,
                                                            const std::vector<size_t> &_model_indices,
                                                            nc::vfs::NativeHost &_native_host,
                                                            std::optional<size_t> _lead_index,
                                                            VFSListingItem *_out_lead,
                                                            size_t *_out_skipped)
{
    nc::vfs::ListingInput input;
    input.hosts.reset(nc::base::variable_container<>::type::common);
    input.hosts[0] = _native_host.SharedPtr();
    input.directories.reset(nc::base::variable_container<>::type::dense);
    input.sizes.reset(nc::base::variable_container<>::type::dense);

    size_t skipped = 0;
    std::optional<size_t> lead_pos;
    input.filenames.reserve(_model_indices.size());
    input.unix_modes.reserve(_model_indices.size());
    input.unix_types.reserve(_model_indices.size());

    for( const size_t idx : _model_indices ) {
        if( idx >= _tab.items.size() )
            continue;
        const auto &item = _tab.items[idx];
        if( item.status == CollectedItemStatus::Missing || item.status == CollectedItemStatus::Unmounted ) {
            ++skipped;
            continue;
        }
        const size_t pos = input.filenames.size();
        input.directories.insert(pos, item.directory);
        input.filenames.emplace_back(item.filename);
        input.unix_modes.emplace_back(item.is_dir ? (S_IFDIR | 0755) : (S_IFREG | 0644));
        input.unix_types.emplace_back(item.is_dir ? DT_DIR : DT_REG);
        input.sizes.insert(pos, item.is_dir ? 0 : item.size);
        if( _lead_index && *_lead_index == idx )
            lead_pos = pos;
    }

    if( _out_skipped )
        *_out_skipped = skipped;

    if( input.filenames.empty() )
        return {};

    const auto listing = VFSListing::Build(std::move(input));
    std::vector<VFSListingItem> result;
    result.reserve(listing->Count());
    for( unsigned i = 0; i < listing->Count(); ++i )
        result.push_back(listing->Item(i));
    if( _out_lead && lead_pos && *lead_pos < result.size() )
        *_out_lead = result[*lead_pos];
    return result;
}

NSColor *MissingTintColor(bool _is_dark)
{
    return [NSColor.systemRedColor colorWithAlphaComponent:_is_dark ? 0.14 : 0.08];
}

NSColor *UnmountedTintColor(bool _is_dark)
{
    return [NSColor.systemOrangeColor colorWithAlphaComponent:_is_dark ? 0.14 : 0.08];
}

bool ThemeIsDark(const nc::Theme &_theme) noexcept
{
    return _theme.AppearanceType() == nc::ThemeAppearance::Dark;
}

NSButton *MakeCompactIconButton(NSString *_symbol, NSString *_tooltip, id _target, SEL _action)
{
    NSButton *const btn = [[NSButton alloc] initWithFrame:NSZeroRect];
    btn.translatesAutoresizingMaskIntoConstraints = false;
    btn.bezelStyle = NSBezelStyleAccessoryBarAction;
    btn.bordered = false;
    btn.imagePosition = NSImageOnly;
    NSImageSymbolConfiguration *const cfg = [NSImageSymbolConfiguration configurationWithPointSize:12.0
                                                                                            weight:NSFontWeightMedium];
    btn.image = [[NSImage imageWithSystemSymbolName:_symbol
                           accessibilityDescription:_tooltip] imageWithSymbolConfiguration:cfg];
    btn.toolTip = _tooltip;
    btn.target = _target;
    btn.action = _action;
    btn.focusRingType = NSFocusRingTypeNone;
    return btn;
}

NSButton *MakeFooterButton(NSString *_title, id _target, SEL _action)
{
    NSButton *const btn = [NSButton buttonWithTitle:_title target:_target action:_action];
    btn.translatesAutoresizingMaskIntoConstraints = false;
    btn.bezelStyle = NSBezelStyleRounded;
    btn.controlSize = NSControlSizeSmall;
    btn.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    return btn;
}

} // namespace

// ============================================================================
// NCFileCollectorSeparatorLine
// ============================================================================

@interface NCFileCollectorSeparatorLine : NSView
@property(nonatomic, strong) NSColor *lineColor;
@end

@implementation NCFileCollectorSeparatorLine
@synthesize lineColor = _lineColor;

- (BOOL)wantsUpdateLayer
{
    return true;
}

- (void)updateLayer
{
    self.layer.backgroundColor = (self.lineColor ?: NSColor.separatorColor).CGColor;
}

- (void)setLineColor:(NSColor *)lineColor
{
    _lineColor = lineColor;
    self.needsDisplay = true;
}

@end

// ============================================================================
// NCFileCollectorDropBorderView — matches panel 2pt rounded accent drop frame
// ============================================================================

@interface NCFileCollectorDropBorderView : NSView
@property(nonatomic) bool active;
@property(nonatomic, strong) NSColor *borderColor;
@end

@implementation NCFileCollectorDropBorderView
@synthesize active = _active;
@synthesize borderColor = _borderColor;

- (NSView *)hitTest:(NSPoint) [[maybe_unused]] _point
{
    return nil;
}

- (void)setActive:(bool)active
{
    if( _active == active )
        return;
    _active = active;
    self.hidden = !active;
    self.needsDisplay = true;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    if( !self.active )
        return;
    NSColor *const accent = self.borderColor ?: NSColor.controlAccentColor;
    const NSRect inset = NSInsetRect(self.bounds, 2.0, 2.0);
    NSBezierPath *const path = [NSBezierPath bezierPathWithRoundedRect:inset
                                                               xRadius:kDropCornerRadius
                                                               yRadius:kDropCornerRadius];
    [[accent colorWithAlphaComponent:0.08] setFill];
    [path fill];
    [accent setStroke];
    path.lineWidth = 2.0;
    [path stroke];
}

@end

// ============================================================================
// NCFileCollectorEmptyView — dashed tray drop-zone overlay
// ============================================================================

@interface NCFileCollectorEmptyView : NSView
- (void)configureWithIcon:(NSString *)_symbol title:(NSString *)_title subtitle:(NSString *)_subtitle;
- (void)applyTheme:(const nc::Theme &)_theme;
@end

@implementation NCFileCollectorEmptyView {
    NSView *m_Card;
    NSImageView *m_IconView;
    NSTextField *m_TitleField;
    NSTextField *m_SubtitleField;
    CAShapeLayer *m_DashLayer;
    NSString *m_SymbolName;
}

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;

        m_Card = [[NSView alloc] initWithFrame:NSZeroRect];
        m_Card.translatesAutoresizingMaskIntoConstraints = false;
        m_Card.wantsLayer = true;
        m_Card.layer.cornerRadius = 12.0;

        m_DashLayer = [CAShapeLayer layer];
        m_DashLayer.fillColor = NSColor.clearColor.CGColor;
        m_DashLayer.lineWidth = 1.25;
        m_DashLayer.lineDashPattern = @[@5, @4];
        [m_Card.layer addSublayer:m_DashLayer];

        m_IconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        m_IconView.translatesAutoresizingMaskIntoConstraints = false;
        m_IconView.imageScaling = NSImageScaleProportionallyDown;

        m_TitleField = [NSTextField labelWithString:@""];
        m_TitleField.translatesAutoresizingMaskIntoConstraints = false;
        m_TitleField.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
        m_TitleField.alignment = NSTextAlignmentCenter;

        m_SubtitleField = [NSTextField wrappingLabelWithString:@""];
        m_SubtitleField.translatesAutoresizingMaskIntoConstraints = false;
        m_SubtitleField.font = [NSFont systemFontOfSize:11.5];
        m_SubtitleField.alignment = NSTextAlignmentCenter;
        m_SubtitleField.maximumNumberOfLines = 0;

        [self addSubview:m_Card];
        [m_Card addSubview:m_IconView];
        [m_Card addSubview:m_TitleField];
        [m_Card addSubview:m_SubtitleField];

        NSLayoutConstraint *const preferred_w = [m_Card.widthAnchor constraintEqualToConstant:288.0];
        preferred_w.priority = NSLayoutPriorityDefaultHigh;

        [NSLayoutConstraint activateConstraints:@[
            [m_Card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [m_Card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_Card.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor constant:-32.0],
            [m_Card.widthAnchor constraintGreaterThanOrEqualToConstant:210.0],
            preferred_w,

            [m_IconView.topAnchor constraintEqualToAnchor:m_Card.topAnchor constant:24.0],
            [m_IconView.centerXAnchor constraintEqualToAnchor:m_Card.centerXAnchor],
            [m_IconView.widthAnchor constraintEqualToConstant:30.0],
            [m_IconView.heightAnchor constraintEqualToConstant:30.0],

            [m_TitleField.topAnchor constraintEqualToAnchor:m_IconView.bottomAnchor constant:10.0],
            [m_TitleField.leadingAnchor constraintEqualToAnchor:m_Card.leadingAnchor constant:20.0],
            [m_TitleField.trailingAnchor constraintEqualToAnchor:m_Card.trailingAnchor constant:-20.0],

            [m_SubtitleField.topAnchor constraintEqualToAnchor:m_TitleField.bottomAnchor constant:6.0],
            [m_SubtitleField.leadingAnchor constraintEqualToAnchor:m_Card.leadingAnchor constant:20.0],
            [m_SubtitleField.trailingAnchor constraintEqualToAnchor:m_Card.trailingAnchor constant:-20.0],
            [m_SubtitleField.bottomAnchor constraintEqualToAnchor:m_Card.bottomAnchor constant:-24.0],
        ]];
    }
    return self;
}

- (NSView *)hitTest:(NSPoint) [[maybe_unused]] _point
{
    return nil;
}

- (void)layout
{
    [super layout];
    const CGRect b = m_Card.bounds;
    if( b.size.width > 2 && b.size.height > 2 ) {
        CGPathRef path = CGPathCreateWithRoundedRect(CGRectInset(b, 0.75, 0.75), 12.0, 12.0, nullptr);
        m_DashLayer.path = path;
        CGPathRelease(path);
    }
}

- (void)configureWithIcon:(NSString *)_symbol title:(NSString *)_title subtitle:(NSString *)_subtitle
{
    m_SymbolName = [_symbol copy];
    NSImageSymbolConfiguration *const cfg = [NSImageSymbolConfiguration configurationWithPointSize:24.0
                                                                                            weight:NSFontWeightLight];
    m_IconView.image = [[NSImage imageWithSystemSymbolName:_symbol
                                  accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
    m_TitleField.stringValue = _title ?: @"";
    m_SubtitleField.stringValue = _subtitle ?: @"";
}

- (void)applyTheme:(const nc::Theme &)_theme
{
    const bool is_dark = ThemeIsDark(_theme);
    [_theme.Appearance() performAsCurrentDrawingAppearance:^{
      m_DashLayer.strokeColor = [NSColor.separatorColor colorWithAlphaComponent:is_dark ? 0.55 : 0.75].CGColor;
      m_Card.layer.backgroundColor = [NSColor.labelColor colorWithAlphaComponent:is_dark ? 0.03 : 0.025].CGColor;
      m_TitleField.textColor = NSColor.labelColor;
      m_SubtitleField.textColor = NSColor.secondaryLabelColor;
      NSColor *const icon_color = [NSColor.secondaryLabelColor colorWithAlphaComponent:0.85];
      m_IconView.contentTintColor = icon_color;
      if( m_SymbolName.length > 0 ) {
          NSImageSymbolConfiguration *const cfg =
              [[NSImageSymbolConfiguration configurationWithPointSize:24.0 weight:NSFontWeightLight]
                  configurationByApplyingConfiguration:[NSImageSymbolConfiguration
                                                           configurationWithHierarchicalColor:icon_color]];
          m_IconView.image = [[NSImage imageWithSystemSymbolName:m_SymbolName
                                        accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
      }
    }];
    self.needsDisplay = true;
}

@end

// ============================================================================
// NCFileCollectorTabScrollView — horizontal tab strip with fade mask & drag scroll
// ============================================================================

@interface NCFileCollectorTabScrollView : NSScrollView
@property(nonatomic, copy) void (^onScrollOffsetChanged)(void);
@property(nonatomic, readonly) bool canScrollLeft;
@property(nonatomic, readonly) bool canScrollRight;
- (void)syncDocumentWidth:(CGFloat)_content_width height:(CGFloat)_height;
- (void)scrollToHorizontalOffset:(CGFloat)_offset;
- (void)scrollRectToVisibleHorizontally:(NSRect)_rect padding:(CGFloat)_padding;
- (void)updateEdgeFadeMask;
- (void)updateAutoScrollForDragLocationInWindow:(NSPoint)_location_in_window;
- (void)stopAutoScroll;
@end

@implementation NCFileCollectorTabScrollView {
    CAGradientLayer *m_FadeMaskLayer;
    NSTimer *m_DragScrollTimer;
    CGFloat m_DragScrollVelocity;
}

@synthesize onScrollOffsetChanged;

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.drawsBackground = false;
        self.hasHorizontalScroller = false;
        self.hasVerticalScroller = false;
        self.borderType = NSNoBorder;
        self.wantsLayer = true;
        self.horizontalScrollElasticity = NSScrollElasticityAllowed;
        self.verticalScrollElasticity = NSScrollElasticityNone;
        self.contentView.postsBoundsChangedNotifications = true;
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onContentViewBoundsDidChange:)
                                                   name:NSViewBoundsDidChangeNotification
                                                 object:self.contentView];
        [self registerForDraggedTypes:@[FilesDraggingSource.privateDragUTI, FilesDraggingSource.fileURLsDragUTI]];
    }
    return self;
}

- (void)dealloc
{
    [m_DragScrollTimer invalidate];
    m_DragScrollTimer = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (bool)canScrollLeft
{
    return self.contentView.bounds.origin.x > 0.5;
}

- (bool)canScrollRight
{
    const CGFloat doc_w = self.documentView ? self.documentView.bounds.size.width : 0.0;
    const CGFloat vis_w = self.contentView.bounds.size.width;
    const CGFloat max_x = std::max<CGFloat>(0.0, doc_w - vis_w);
    return self.contentView.bounds.origin.x < max_x - 0.5;
}

- (void)onContentViewBoundsDidChange:(NSNotification *) [[maybe_unused]] _note
{
    [self updateEdgeFadeMask];
    if( self.onScrollOffsetChanged )
        self.onScrollOffsetChanged();
}

- (void)layout
{
    [super layout];
    [self updateEdgeFadeMask];
}

- (void)syncDocumentWidth:(CGFloat)_content_width height:(CGFloat)_height
{
    NSView *const doc = self.documentView;
    if( doc == nil )
        return;
    const CGFloat vis_w = self.contentView.bounds.size.width;
    const CGFloat target_w = std::max<CGFloat>(_content_width, vis_w);
    const NSRect cur = doc.frame;
    if( std::fabs(cur.size.width - target_w) > 0.5 || std::fabs(cur.size.height - _height) > 0.5 )
        [doc setFrameSize:NSMakeSize(target_w, _height)];

    const CGFloat max_x = std::max<CGFloat>(0.0, target_w - vis_w);
    const CGFloat cur_x = self.contentView.bounds.origin.x;
    const CGFloat clamped_x = std::clamp<CGFloat>(cur_x, 0.0, max_x);
    if( std::fabs(clamped_x - cur_x) > 0.5 ) {
        [self.contentView scrollToPoint:NSMakePoint(clamped_x, 0.0)];
        [self reflectScrolledClipView:self.contentView];
    }
    [self updateEdgeFadeMask];
}

- (void)scrollToHorizontalOffset:(CGFloat)_offset
{
    const CGFloat doc_w = self.documentView ? self.documentView.bounds.size.width : 0.0;
    const CGFloat vis_w = self.contentView.bounds.size.width;
    const CGFloat max_x = std::max<CGFloat>(0.0, doc_w - vis_w);
    const CGFloat clamped = std::clamp<CGFloat>(_offset, 0.0, max_x);
    if( std::fabs(self.contentView.bounds.origin.x - clamped) > 0.1 ) {
        [self.contentView scrollToPoint:NSMakePoint(clamped, 0.0)];
        [self reflectScrolledClipView:self.contentView];
    }
    [self updateEdgeFadeMask];
    if( self.onScrollOffsetChanged )
        self.onScrollOffsetChanged();
}

- (void)scrollRectToVisibleHorizontally:(NSRect)_rect padding:(CGFloat)_padding
{
    const CGFloat vis_x = self.contentView.bounds.origin.x;
    const CGFloat vis_w = self.contentView.bounds.size.width;
    if( vis_w <= 0.0 )
        return;
    const CGFloat vis_max = vis_x + vis_w;
    if( NSMinX(_rect) < vis_x ) {
        [self scrollToHorizontalOffset:std::max<CGFloat>(0.0, NSMinX(_rect) - _padding)];
    }
    else if( NSMaxX(_rect) > vis_max ) {
        [self scrollToHorizontalOffset:NSMaxX(_rect) + _padding - vis_w];
    }
}

- (void)scrollWheel:(NSEvent *)_event
{
    const CGFloat doc_w = self.documentView ? self.documentView.bounds.size.width : 0.0;
    const CGFloat vis_w = self.contentView.bounds.size.width;
    const CGFloat max_x = std::max<CGFloat>(0.0, doc_w - vis_w);
    if( max_x <= 0.5 ) {
        [super scrollWheel:_event];
        return;
    }
    const CGFloat delta_x = _event.scrollingDeltaX;
    const CGFloat delta_y = _event.scrollingDeltaY;
    const CGFloat raw = (std::fabs(delta_x) >= std::fabs(delta_y)) ? delta_x : delta_y;
    if( std::fabs(raw) < 0.01 ) {
        [super scrollWheel:_event];
        return;
    }
    const CGFloat dx = _event.hasPreciseScrollingDeltas ? -raw : (-raw * kTabWheelLineStepPt);
    [self scrollToHorizontalOffset:self.contentView.bounds.origin.x + dx];
}

- (void)updateEdgeFadeMask
{
    if( self.layer == nil )
        return;
    const CGFloat width = self.bounds.size.width;
    const bool fade_left = self.canScrollLeft;
    const bool fade_right = self.canScrollRight;
    [CATransaction begin];
    [CATransaction setDisableActions:true];
    if( (!fade_left && !fade_right) || width <= 1.0 ) {
        self.layer.mask = nil;
        [CATransaction commit];
        return;
    }
    if( m_FadeMaskLayer == nil ) {
        m_FadeMaskLayer = [CAGradientLayer layer];
        m_FadeMaskLayer.startPoint = CGPointMake(0.0, 0.5);
        m_FadeMaskLayer.endPoint = CGPointMake(1.0, 0.5);
    }
    m_FadeMaskLayer.frame = self.bounds;
    const CGFloat fade_frac = std::min<CGFloat>(kTabEdgeFadeWidth, width * 0.25) / width;
    const CGColorRef clear_c = NSColor.clearColor.CGColor;
    const CGColorRef opaque_c = NSColor.blackColor.CGColor;
    if( fade_left && fade_right ) {
        m_FadeMaskLayer.colors =
            @[(__bridge id)clear_c, (__bridge id)opaque_c, (__bridge id)opaque_c, (__bridge id)clear_c];
        m_FadeMaskLayer.locations = @[@0.0, @(fade_frac), @(1.0 - fade_frac), @1.0];
    }
    else if( fade_left ) {
        m_FadeMaskLayer.colors = @[(__bridge id)clear_c, (__bridge id)opaque_c, (__bridge id)opaque_c];
        m_FadeMaskLayer.locations = @[@0.0, @(fade_frac), @1.0];
    }
    else {
        m_FadeMaskLayer.colors = @[(__bridge id)opaque_c, (__bridge id)opaque_c, (__bridge id)clear_c];
        m_FadeMaskLayer.locations = @[@0.0, @(1.0 - fade_frac), @1.0];
    }
    if( self.layer.mask != m_FadeMaskLayer )
        self.layer.mask = m_FadeMaskLayer;
    [CATransaction commit];
}

- (void)updateAutoScrollForDragLocationInWindow:(NSPoint)_location_in_window
{
    const NSPoint pt = [self convertPoint:_location_in_window fromView:nil];
    const NSSize sz = self.bounds.size;
    if( pt.y < -8.0 || pt.y > sz.height + 8.0 || pt.x < -8.0 || pt.x > sz.width + 8.0 ) {
        [self stopAutoScroll];
        return;
    }
    CGFloat velocity = 0.0;
    if( pt.x < kTabAutoScrollEdgeWidth && self.canScrollLeft )
        velocity = -kTabAutoScrollStepPt;
    else if( pt.x > sz.width - kTabAutoScrollEdgeWidth && self.canScrollRight )
        velocity = kTabAutoScrollStepPt;

    if( velocity == 0.0 ) {
        [self stopAutoScroll];
        return;
    }
    m_DragScrollVelocity = velocity;
    if( m_DragScrollTimer == nil ) {
        __weak NCFileCollectorTabScrollView *weak_self = self;
        m_DragScrollTimer = [NSTimer
            timerWithTimeInterval:(1.0 / 60.0)
                          repeats:true
                            block:^(NSTimer *) {
                              NCFileCollectorTabScrollView *const me = weak_self;
                              if( me == nil )
                                  return;
                              const CGFloat doc_w = me.documentView ? me.documentView.bounds.size.width : 0.0;
                              const CGFloat vis_w = me.contentView.bounds.size.width;
                              const CGFloat max_x = std::max<CGFloat>(0.0, doc_w - vis_w);
                              const CGFloat cur_x = me.contentView.bounds.origin.x;
                              const CGFloat next_x = std::clamp<CGFloat>(cur_x + me->m_DragScrollVelocity, 0.0, max_x);
                              if( std::fabs(next_x - cur_x) <= 0.01 ) {
                                  [me stopAutoScroll];
                                  return;
                              }
                              [me scrollToHorizontalOffset:next_x];
                            }];
        [NSRunLoop.mainRunLoop addTimer:m_DragScrollTimer forMode:NSRunLoopCommonModes];
    }
}

- (void)stopAutoScroll
{
    [m_DragScrollTimer invalidate];
    m_DragScrollTimer = nil;
    m_DragScrollVelocity = 0.0;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)_sender
{
    [self updateAutoScrollForDragLocationInWindow:_sender.draggingLocation];
    return NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)_sender
{
    [self updateAutoScrollForDragLocationInWindow:_sender.draggingLocation];
    return NSDragOperationNone;
}

- (void)draggingExited:(id<NSDraggingInfo>) [[maybe_unused]] _sender
{
    [self stopAutoScroll];
}

- (void)draggingEnded:(id<NSDraggingInfo>) [[maybe_unused]] _sender
{
    [self stopAutoScroll];
}

@end

static NCFileCollectorTabScrollView *EnclosingTabScrollView(NSView *_view)
{
    for( NSView *v = _view.superview; v != nil; v = v.superview ) {
        if( NCFileCollectorTabScrollView *const sv = nc::objc_cast<NCFileCollectorTabScrollView>(v) )
            return sv;
    }
    return nil;
}

// ============================================================================
// NCFileCollectorTabPill — rounded project tab with badge, red dot, drop & rename
// ============================================================================

@interface NCFileCollectorTabPill : NSView <NSTextFieldDelegate>
@property(nonatomic, copy) NSString *collectionId;
@property(nonatomic, copy) NSString *title;
@property(nonatomic) size_t itemCount;
@property(nonatomic) size_t missingCount;
@property(nonatomic) bool active;
@property(nonatomic) bool canClose;
@property(nonatomic, copy) void (^onSelect)(NSString *collectionId);
@property(nonatomic, copy) void (^onRename)(NSString *collectionId, NSString *newTitle);
@property(nonatomic, copy) bool (^shouldAcceptDrop)(id<NSDraggingInfo> info);
@property(nonatomic, copy) void (^onDropPaths)(NSString *collectionId, id<NSDraggingInfo> info);
@property(nonatomic, copy) void (^onContextAction)(NSString *collectionId, NSString *action);
- (void)beginRename;
- (void)applyTheme:(const nc::Theme &)_theme;
@end

@implementation NCFileCollectorTabPill {
    std::shared_ptr<const nc::Theme> m_Theme;
    NSTextField *m_TitleLabel;
    NSTextField *m_CountLabel;
    NSTextField *m_RenameField;
    NSView *m_MissingDot;
    NSTrackingArea *m_TrackingArea;
    bool m_Hovered;
    bool m_DropHighlighted;
    NSTimer *m_HoverSwitchTimer;
    std::vector<NSLayoutConstraint *> m_SizeConstraints;
}

@synthesize collectionId;
@synthesize title = _title;
@synthesize itemCount = _itemCount;
@synthesize missingCount = _missingCount;
@synthesize active = _active;
@synthesize canClose;
@synthesize onSelect;
@synthesize onRename;
@synthesize shouldAcceptDrop;
@synthesize onDropPaths;
@synthesize onContextAction;

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.wantsLayer = true;
        self.layer.cornerRadius = 6.0;
        self.layer.masksToBounds = true;

        m_MissingDot = [[NSView alloc] initWithFrame:NSZeroRect];
        m_MissingDot.translatesAutoresizingMaskIntoConstraints = false;
        m_MissingDot.wantsLayer = true;
        m_MissingDot.layer.cornerRadius = 2.5;
        m_MissingDot.hidden = true;

        m_TitleLabel = [NSTextField labelWithString:@""];
        m_TitleLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_TitleLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
        m_TitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [m_TitleLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                               forOrientation:NSLayoutConstraintOrientationHorizontal];

        m_CountLabel = [NSTextField labelWithString:@"0"];
        m_CountLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_CountLabel.font = [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular];

        m_RenameField = [[NSTextField alloc] initWithFrame:NSZeroRect];
        m_RenameField.translatesAutoresizingMaskIntoConstraints = false;
        m_RenameField.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
        m_RenameField.bordered = true;
        m_RenameField.bezeled = true;
        m_RenameField.bezelStyle = NSTextFieldRoundedBezel;
        m_RenameField.focusRingType = NSFocusRingTypeNone;
        m_RenameField.delegate = self;
        m_RenameField.hidden = true;

        [self addSubview:m_MissingDot];
        [self addSubview:m_TitleLabel];
        [self addSubview:m_CountLabel];
        [self addSubview:m_RenameField];

        [NSLayoutConstraint activateConstraints:@[
            [self.heightAnchor constraintEqualToConstant:22.0],
            [self.widthAnchor constraintLessThanOrEqualToConstant:170.0],

            [m_MissingDot.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:7.0],
            [m_MissingDot.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_MissingDot.widthAnchor constraintEqualToConstant:5.0],
            [m_MissingDot.heightAnchor constraintEqualToConstant:5.0],

            [m_TitleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_CountLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_CountLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-7.0],
            [m_TitleLabel.trailingAnchor constraintEqualToAnchor:m_CountLabel.leadingAnchor constant:-4.0],

            [m_RenameField.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:3.0],
            [m_RenameField.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-3.0],
            [m_RenameField.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_RenameField.widthAnchor constraintGreaterThanOrEqualToConstant:64.0],
        ]];

        [self updateDotLayout];

        [self registerForDraggedTypes:@[FilesDraggingSource.privateDragUTI, FilesDraggingSource.fileURLsDragUTI]];
    }
    return self;
}

- (void)dealloc
{
    [m_HoverSwitchTimer invalidate];
}

- (void)updateDotLayout
{
    for( NSLayoutConstraint *c : m_SizeConstraints )
        c.active = false;
    m_SizeConstraints.clear();

    const CGFloat leading = self.missingCount > 0 ? 16.0 : 8.0;
    NSLayoutConstraint *const c = [m_TitleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor
                                                                             constant:leading];
    c.active = true;
    m_SizeConstraints.push_back(c);
}

- (void)setTitle:(NSString *)title
{
    _title = [title copy];
    m_TitleLabel.stringValue = title ?: @"";
    self.toolTip = title;
}

- (void)setItemCount:(size_t)itemCount
{
    _itemCount = itemCount;
    m_CountLabel.stringValue = [NSString stringWithFormat:@"%zu", itemCount];
}

- (void)setMissingCount:(size_t)missingCount
{
    _missingCount = missingCount;
    m_MissingDot.hidden = (missingCount == 0);
    [self updateDotLayout];
    if( m_Theme )
        [self applyTheme:*m_Theme];
}

- (void)setActive:(bool)active
{
    _active = active;
    if( m_Theme )
        [self applyTheme:*m_Theme];
}

- (void)setThemeSnapshot:(std::shared_ptr<const nc::Theme>)_theme
{
    m_Theme = std::move(_theme);
    if( m_Theme )
        [self applyTheme:*m_Theme];
}

- (void)applyTheme:(const nc::Theme &)_theme
{
    const bool is_dark = ThemeIsDark(_theme);
    [_theme.Appearance() performAsCurrentDrawingAppearance:^{
      m_MissingDot.layer.backgroundColor = NSColor.systemRedColor.CGColor;

      if( m_DropHighlighted ) {
          NSColor *const accent = _theme.FilePanelsGeneralDropBorderColor() ?: NSColor.controlAccentColor;
          self.layer.backgroundColor = [accent colorWithAlphaComponent:0.20].CGColor;
          self.layer.borderColor = accent.CGColor;
          self.layer.borderWidth = 1.5;
          m_TitleLabel.textColor = NSColor.labelColor;
          m_CountLabel.textColor = NSColor.secondaryLabelColor;
      }
      else if( self.active ) {
          NSColor *const active_bg =
              is_dark ? [NSColor colorWithWhite:1.0 alpha:0.14] : [NSColor colorWithWhite:0.0 alpha:0.09];
          self.layer.backgroundColor = active_bg.CGColor;
          self.layer.borderColor = [NSColor.separatorColor colorWithAlphaComponent:is_dark ? 0.35 : 0.25].CGColor;
          self.layer.borderWidth = 0.5;
          m_TitleLabel.textColor = NSColor.labelColor;
          m_CountLabel.textColor = NSColor.secondaryLabelColor;
      }
      else if( m_Hovered ) {
          NSColor *const hover_bg =
              is_dark ? [NSColor colorWithWhite:1.0 alpha:0.08] : [NSColor colorWithWhite:0.0 alpha:0.05];
          self.layer.backgroundColor = hover_bg.CGColor;
          self.layer.borderWidth = 0.0;
          m_TitleLabel.textColor = NSColor.labelColor;
          m_CountLabel.textColor = NSColor.tertiaryLabelColor;
      }
      else {
          self.layer.backgroundColor = NSColor.clearColor.CGColor;
          self.layer.borderWidth = 0.0;
          m_TitleLabel.textColor = NSColor.secondaryLabelColor;
          m_CountLabel.textColor = NSColor.tertiaryLabelColor;
      }
    }];
}

- (void)syncHoveredFromMouse
{
    bool hovered = false;
    if( self.window != nil && self.window.isKeyWindow && !self.hiddenOrHasHiddenAncestor ) {
        const NSPoint pt = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
        hovered = NSPointInRect(pt, self.visibleRect);
    }
    if( m_Hovered == hovered )
        return;
    m_Hovered = hovered;
    if( m_Theme )
        [self applyTheme:*m_Theme];
}

- (void)viewWillMoveToWindow:(NSWindow *)_new_window
{
    [super viewWillMoveToWindow:_new_window];
    if( m_Hovered ) {
        m_Hovered = false;
        if( m_Theme )
            [self applyTheme:*m_Theme];
    }
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_TrackingArea != nil )
        [self removeTrackingArea:m_TrackingArea];
    m_TrackingArea = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
               owner:self
            userInfo:nil];
    [self addTrackingArea:m_TrackingArea];
    [self syncHoveredFromMouse];
}

- (void)mouseEntered:(NSEvent *) [[maybe_unused]] _event
{
    m_Hovered = true;
    if( m_Theme )
        [self applyTheme:*m_Theme];
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    m_Hovered = false;
    if( m_Theme )
        [self applyTheme:*m_Theme];
}

- (void)mouseDown:(NSEvent *)_event
{
    if( _event.clickCount == 2 ) {
        [self beginRename];
        return;
    }
    if( self.onSelect )
        self.onSelect(self.collectionId);
}

- (void)beginRename
{
    if( NCFileCollectorTabScrollView *const sv = EnclosingTabScrollView(self) ) {
        if( sv.documentView != nil ) {
            const NSRect rect = [sv.documentView convertRect:self.bounds fromView:self];
            [sv scrollRectToVisibleHorizontally:rect padding:kTabScrollPadding];
        }
    }
    m_TitleLabel.hidden = true;
    m_CountLabel.hidden = true;
    m_MissingDot.hidden = true;
    m_RenameField.hidden = false;
    m_RenameField.stringValue = self.title ?: @"";
    if( [self.window makeFirstResponder:m_RenameField] ) {
        if( NSText *const editor = m_RenameField.currentEditor )
            [editor selectAll:nil];
    }
}

- (void)finishRenameCommit:(bool)_commit
{
    if( m_RenameField.hidden )
        return;
    NSString *const new_title =
        [m_RenameField.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    m_RenameField.hidden = true;
    m_TitleLabel.hidden = false;
    m_CountLabel.hidden = false;
    m_MissingDot.hidden = (self.missingCount == 0);
    if( _commit && new_title.length > 0 && ![new_title isEqualToString:self.title] && self.onRename )
        self.onRename(self.collectionId, new_title);
}

- (void)controlTextDidEndEditing:(NSNotification *) [[maybe_unused]] _obj
{
    [self finishRenameCommit:true];
}

- (BOOL)control:(NSControl *) [[maybe_unused]] _control
               textView:(NSTextView *) [[maybe_unused]] _text_view
    doCommandBySelector:(SEL)_command
{
    if( _command == @selector(cancelOperation:) ) {
        [self finishRenameCommit:false];
        return true;
    }
    if( _command == @selector(insertNewline:) ) {
        [self finishRenameCommit:true];
        return true;
    }
    return false;
}

- (NSMenu *)menuForEvent:(NSEvent *) [[maybe_unused]] _event
{
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = false;
    auto add = [&](NSString *menu_title, NSString *menu_tag, bool menu_enabled = true) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:menu_title
                                                            action:@selector(onMenuItemAction:)
                                                     keyEquivalent:@""];
        item.target = self;
        item.representedObject = menu_tag;
        item.enabled = menu_enabled;
        [menu addItem:item];
    };
    add(Loc(@"Rename…"), @"rename");
    add(Loc(@"Copy File Paths"), @"copy_paths", self.itemCount > 0);
    [menu addItem:NSMenuItem.separatorItem];
    add(Loc(@"Clean Missing Items"), @"clean_missing", self.missingCount > 0);
    add(Loc(@"Clear Collection"), @"clear", self.itemCount > 0);
    [menu addItem:NSMenuItem.separatorItem];
    add(Loc(@"Close Collection"), @"delete", self.canClose);
    return menu;
}

- (void)onMenuItemAction:(NSMenuItem *)_sender
{
    NSString *const action = nc::objc_cast<NSString>(_sender.representedObject);
    if( [action isEqualToString:@"rename"] ) {
        [self beginRename];
        return;
    }
    if( self.onContextAction && action != nil )
        self.onContextAction(self.collectionId, action);
}

// Drag-and-drop directly onto a tab pill (and auto-switch after 400ms hover).
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)_sender
{
    [EnclosingTabScrollView(self) updateAutoScrollForDragLocationInWindow:_sender.draggingLocation];
    if( self.shouldAcceptDrop && !self.shouldAcceptDrop(_sender) )
        return NSDragOperationNone;

    const bool is_local_source = nc::objc_cast<FilesDraggingSource>(_sender.draggingSource) != nil;
    if( is_local_source ||
        [_sender.draggingPasteboard availableTypeFromArray:@[FilesDraggingSource.fileURLsDragUTI]] != nil ) {
        if( is_local_source ) {
            _sender.numberOfValidItemsForDrop = 1;
            _sender.draggingFormation = NSDraggingFormationNone;
        }
        m_DropHighlighted = true;
        if( m_Theme )
            [self applyTheme:*m_Theme];
        if( !self.active ) {
            [m_HoverSwitchTimer invalidate];
            __weak NCFileCollectorTabPill *weak_self = self;
            m_HoverSwitchTimer = [NSTimer
                scheduledTimerWithTimeInterval:0.40
                                       repeats:false
                                         block:^(NSTimer *) {
                                           NCFileCollectorTabPill *const me = weak_self;
                                           if( me != nil && me->m_DropHighlighted && !me.active && me.onSelect )
                                               me.onSelect(me.collectionId);
                                         }];
        }
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)_sender
{
    [EnclosingTabScrollView(self) updateAutoScrollForDragLocationInWindow:_sender.draggingLocation];
    return m_DropHighlighted ? NSDragOperationCopy : NSDragOperationNone;
}

- (void)draggingExited:(id<NSDraggingInfo>) [[maybe_unused]] _sender
{
    [EnclosingTabScrollView(self) stopAutoScroll];
    [m_HoverSwitchTimer invalidate];
    m_HoverSwitchTimer = nil;
    m_DropHighlighted = false;
    if( m_Theme )
        [self applyTheme:*m_Theme];
}

- (void)draggingEnded:(id<NSDraggingInfo>) [[maybe_unused]] _sender
{
    [EnclosingTabScrollView(self) stopAutoScroll];
    [m_HoverSwitchTimer invalidate];
    m_HoverSwitchTimer = nil;
    m_DropHighlighted = false;
    if( m_Theme )
        [self applyTheme:*m_Theme];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)_sender
{
    [EnclosingTabScrollView(self) stopAutoScroll];
    [m_HoverSwitchTimer invalidate];
    m_HoverSwitchTimer = nil;
    m_DropHighlighted = false;
    if( m_Theme )
        [self applyTheme:*m_Theme];
    if( self.onDropPaths ) {
        self.onDropPaths(self.collectionId, _sender);
        return true;
    }
    return false;
}

@end

// ============================================================================
// NCFileCollectorRowCellView — 40pt double-line item row
// ============================================================================

@interface NCFileCollectorRowCellView : NSTableCellView
@property(nonatomic, readonly) bool rowHovered;
@property(nonatomic, copy) void (^onRemoveClicked)(NSString *path);
- (void)configureWithItem:(const CollectedItem &)_item
                     icon:(NSImage *)_icon
              qsHighlight:(nc::panel::data::QuickSearchHighlight)_qs_highlight;
- (void)setRowHovered:(bool)_hovered;
@end

@implementation NCFileCollectorRowCellView {
    NSImageView *m_IconView;
    NSTextField *m_NameField;
    NSTextField *m_DirField;
    NSTextField *m_SizeField;
    NSView *m_StatusPill;
    NSTextField *m_StatusLabel;
    NSButton *m_RemoveButton;
    NSLayoutConstraint *m_NameTrailingToSize;
    NSLayoutConstraint *m_NameTrailingToPill;
    NSLayoutConstraint *m_NameTrailingToRemove;
    NSLayoutConstraint *m_DirTrailingToRemove;
    NSLayoutConstraint *m_DirTrailingToEdge;
    NSString *m_ItemPath;
    NSString *m_Filename;
    nc::panel::data::QuickSearchHighlight m_QsHighlight;
    CollectedItemStatus m_Status;
    bool m_Hovered;
}

@synthesize onRemoveClicked;

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        m_IconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        m_IconView.translatesAutoresizingMaskIntoConstraints = false;
        m_IconView.imageScaling = NSImageScaleProportionallyDown;

        m_NameField = [NSTextField labelWithString:@""];
        m_NameField.translatesAutoresizingMaskIntoConstraints = false;
        m_NameField.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
        m_NameField.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [m_NameField setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                              forOrientation:NSLayoutConstraintOrientationHorizontal];

        m_DirField = [NSTextField labelWithString:@""];
        m_DirField.translatesAutoresizingMaskIntoConstraints = false;
        m_DirField.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular];
        m_DirField.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [m_DirField setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                             forOrientation:NSLayoutConstraintOrientationHorizontal];

        m_SizeField = [NSTextField labelWithString:@""];
        m_SizeField.translatesAutoresizingMaskIntoConstraints = false;
        m_SizeField.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular];
        m_SizeField.alignment = NSTextAlignmentRight;
        [m_SizeField setContentHuggingPriority:NSLayoutPriorityRequired
                                forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_SizeField setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                              forOrientation:NSLayoutConstraintOrientationHorizontal];

        m_StatusPill = [[NSView alloc] initWithFrame:NSZeroRect];
        m_StatusPill.translatesAutoresizingMaskIntoConstraints = false;
        m_StatusPill.wantsLayer = true;
        m_StatusPill.layer.cornerRadius = 4.0;
        m_StatusPill.hidden = true;

        m_StatusLabel = [NSTextField labelWithString:@""];
        m_StatusLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_StatusLabel.font = [NSFont systemFontOfSize:10.0 weight:NSFontWeightSemibold];
        [m_StatusLabel setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                                forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_StatusPill addSubview:m_StatusLabel];

        m_RemoveButton =
            MakeCompactIconButton(@"xmark.circle.fill", Loc(@"Remove from Collector"), self, @selector(onRemove:));
        m_RemoveButton.hidden = true;

        [self addSubview:m_IconView];
        [self addSubview:m_NameField];
        [self addSubview:m_DirField];
        [self addSubview:m_SizeField];
        [self addSubview:m_StatusPill];
        [self addSubview:m_RemoveButton];

        m_NameTrailingToSize = [m_NameField.trailingAnchor constraintLessThanOrEqualToAnchor:m_SizeField.leadingAnchor
                                                                                    constant:-8.0];
        m_NameTrailingToPill = [m_NameField.trailingAnchor constraintLessThanOrEqualToAnchor:m_StatusPill.leadingAnchor
                                                                                    constant:-8.0];
        m_NameTrailingToRemove =
            [m_NameField.trailingAnchor constraintLessThanOrEqualToAnchor:m_RemoveButton.leadingAnchor constant:-6.0];
        m_DirTrailingToRemove = [m_DirField.trailingAnchor constraintEqualToAnchor:m_RemoveButton.leadingAnchor
                                                                          constant:-6.0];
        m_DirTrailingToEdge = [m_DirField.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10.0];

        [NSLayoutConstraint activateConstraints:@[
            [m_IconView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10.0],
            [m_IconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_IconView.widthAnchor constraintEqualToConstant:24.0],
            [m_IconView.heightAnchor constraintEqualToConstant:24.0],

            [m_NameField.leadingAnchor constraintEqualToAnchor:m_IconView.trailingAnchor constant:9.0],
            [m_NameField.topAnchor constraintEqualToAnchor:self.topAnchor constant:5.0],

            [m_DirField.leadingAnchor constraintEqualToAnchor:m_NameField.leadingAnchor],
            [m_DirField.topAnchor constraintEqualToAnchor:m_NameField.bottomAnchor constant:1.0],

            [m_SizeField.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10.0],
            [m_SizeField.centerYAnchor constraintEqualToAnchor:m_NameField.centerYAnchor],

            [m_StatusPill.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10.0],
            [m_StatusPill.centerYAnchor constraintEqualToAnchor:m_NameField.centerYAnchor],
            [m_StatusPill.heightAnchor constraintEqualToConstant:16.0],

            [m_StatusLabel.leadingAnchor constraintEqualToAnchor:m_StatusPill.leadingAnchor constant:5.0],
            [m_StatusLabel.trailingAnchor constraintEqualToAnchor:m_StatusPill.trailingAnchor constant:-5.0],
            [m_StatusLabel.centerYAnchor constraintEqualToAnchor:m_StatusPill.centerYAnchor],

            [m_RemoveButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8.0],
            [m_RemoveButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_RemoveButton.widthAnchor constraintEqualToConstant:20.0],
            [m_RemoveButton.heightAnchor constraintEqualToConstant:20.0],
        ]];
    }
    return self;
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    [NCPanelFilenameHoverController.shared cancelForAnchorView:m_NameField];
    m_QsHighlight = {};
    m_Hovered = false;
    [self updateTrailingConstraintsForStatus:m_Status];
}

- (bool)rowHovered
{
    return m_Hovered;
}

- (void)updateTrailingConstraintsForStatus:(CollectedItemStatus)_status
{
    const bool show_pill =
        (_status == CollectedItemStatus::Missing || _status == CollectedItemStatus::Unmounted) && !m_Hovered;
    m_SizeField.hidden = show_pill || m_Hovered;
    m_StatusPill.hidden = !show_pill;
    m_RemoveButton.hidden = !m_Hovered;

    if( m_Hovered ) {
        m_DirTrailingToEdge.active = false;
        m_NameTrailingToPill.active = false;
        m_NameTrailingToSize.active = false;
        m_NameTrailingToRemove.active = true;
        m_DirTrailingToRemove.active = true;
    }
    else {
        m_NameTrailingToRemove.active = false;
        m_DirTrailingToRemove.active = false;
        m_NameTrailingToPill.active = false;
        m_NameTrailingToSize.active = false;
        m_DirTrailingToEdge.active = true;
        m_NameTrailingToPill.active = show_pill;
        m_NameTrailingToSize.active = !show_pill;
    }
}

- (void)setBackgroundStyle:(NSBackgroundStyle)_background_style
{
    const bool changed = (self.backgroundStyle != _background_style);
    [super setBackgroundStyle:_background_style];
    if( changed )
        [self applyTextColors];
}

- (void)applyTextColors
{
    const bool is_missing = (m_Status == CollectedItemStatus::Missing);
    const bool is_unmounted = (m_Status == CollectedItemStatus::Unmounted);

    NSFont *const name_font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    NSColor *name_color = NSColor.labelColor;
    NSColor *dir_color = NSColor.secondaryLabelColor;
    NSColor *size_color = NSColor.secondaryLabelColor;

    if( self.backgroundStyle == NSBackgroundStyleEmphasized ) {
        name_color = NSColor.alternateSelectedControlTextColor;
        dir_color = [NSColor.alternateSelectedControlTextColor colorWithAlphaComponent:0.78];
        size_color = [NSColor.alternateSelectedControlTextColor colorWithAlphaComponent:0.85];
        m_RemoveButton.contentTintColor = [NSColor.alternateSelectedControlTextColor colorWithAlphaComponent:0.88];
        if( is_missing ) {
            m_StatusLabel.textColor = NSColor.whiteColor;
            m_StatusPill.layer.backgroundColor = [NSColor.systemRedColor colorWithAlphaComponent:0.82].CGColor;
        }
        else if( is_unmounted ) {
            m_StatusLabel.textColor = NSColor.whiteColor;
            m_StatusPill.layer.backgroundColor = [NSColor.systemOrangeColor colorWithAlphaComponent:0.82].CGColor;
        }
    }
    else {
        if( is_missing ) {
            name_color = NSColor.systemRedColor;
            dir_color = [NSColor.systemRedColor colorWithAlphaComponent:0.75];
            m_StatusLabel.textColor = NSColor.systemRedColor;
            m_StatusPill.layer.backgroundColor = [NSColor.systemRedColor colorWithAlphaComponent:0.15].CGColor;
        }
        else if( is_unmounted ) {
            name_color = NSColor.systemOrangeColor;
            m_StatusLabel.textColor = NSColor.systemOrangeColor;
            m_StatusPill.layer.backgroundColor = [NSColor.systemOrangeColor colorWithAlphaComponent:0.16].CGColor;
        }
        m_RemoveButton.contentTintColor = NSColor.secondaryLabelColor;
    }

    NSMutableParagraphStyle *const pstyle = [NSMutableParagraphStyle new];
    pstyle.lineBreakMode = NSLineBreakByTruncatingMiddle;
    pstyle.allowsDefaultTighteningForTruncation = false;
    NSMutableDictionary<NSAttributedStringKey, id> *const attrs = [@{
        NSFontAttributeName: name_font,
        NSForegroundColorAttributeName: name_color,
        NSParagraphStyleAttributeName: pstyle,
    } mutableCopy];
    if( is_missing )
        attrs[NSStrikethroughStyleAttributeName] = @(NSUnderlineStyleSingle);

    NSMutableAttributedString *const attr = [[NSMutableAttributedString alloc] initWithString:m_Filename ?: @""
                                                                                   attributes:attrs];
    if( !m_QsHighlight.empty() && m_Filename.length > 0 ) {
        const size_t fn_len = static_cast<size_t>(m_Filename.length);
        const auto hl = m_QsHighlight.unpack();
        for( size_t i = 0; i != hl.count; ++i ) {
            if( hl.segments[i].offset < fn_len && hl.segments[i].offset + hl.segments[i].length <= fn_len ) {
                const NSRange range = NSMakeRange(hl.segments[i].offset, hl.segments[i].length);
                [attr addAttribute:NSUnderlineStyleAttributeName value:@(NSUnderlineStyleSingle) range:range];
            }
        }
    }
    m_NameField.attributedStringValue = attr;
    m_DirField.textColor = dir_color;
    m_SizeField.textColor = size_color;
}

- (void)configureWithItem:(const CollectedItem &)_item
                     icon:(NSImage *)_icon
              qsHighlight:(nc::panel::data::QuickSearchHighlight)_qs_highlight
{
    m_ItemPath = [NSString stringWithUTF8StdString:_item.path];
    m_Filename = [NSString stringWithUTF8StdString:_item.filename];
    m_QsHighlight = _qs_highlight;
    m_Status = _item.status;
    m_IconView.image = _icon;

    m_DirField.stringValue = AbbreviateHomePath(_item.directory);
    m_SizeField.stringValue = FormatItemSize(_item);

    if( _item.status == CollectedItemStatus::Missing )
        m_StatusLabel.stringValue = Loc(@"Missing");
    else if( _item.status == CollectedItemStatus::Unmounted )
        m_StatusLabel.stringValue = Loc(@"Unmounted");

    [self applyTextColors];
    [self updateTrailingConstraintsForStatus:_item.status];
    self.toolTip = [NSString stringWithUTF8StdString:_item.path];
}

- (void)setRowHovered:(bool)_hovered
{
    if( m_Hovered == _hovered )
        return;
    m_Hovered = _hovered;
    [self updateTrailingConstraintsForStatus:m_Status];
    if( _hovered && m_Filename.length > 0 ) {
        const NSSize full_size = [m_Filename sizeWithAttributes:@{NSFontAttributeName: m_NameField.font}];
        if( full_size.width > m_NameField.bounds.size.width + 1.0 ) {
            [NCPanelFilenameHoverController.shared scheduleForAnchorView:m_NameField
                                                                filename:m_Filename
                                                                    font:m_NameField.font];
        }
    }
    else {
        [NCPanelFilenameHoverController.shared cancelForAnchorView:m_NameField];
    }
}

- (void)onRemove:(id) [[maybe_unused]] _sender
{
    if( self.onRemoveClicked && m_ItemPath != nil )
        self.onRemoveClicked(m_ItemPath);
}

@end

// ============================================================================
// NCFileCollectorRowView — theme-matched backgrounds + missing/flash tints
// ============================================================================

@interface NCFileCollectorRowView : NSTableRowView
@property(nonatomic) CollectedItemStatus itemStatus;
@property(nonatomic) bool flashHighlighted;
@property(nonatomic) bool oddRow;
- (void)setThemeSnapshot:(std::shared_ptr<const nc::Theme>)_theme;
@end

@implementation NCFileCollectorRowView {
    std::shared_ptr<const nc::Theme> m_Theme;
}
@synthesize itemStatus;
@synthesize flashHighlighted;
@synthesize oddRow;

- (void)setThemeSnapshot:(std::shared_ptr<const nc::Theme>)_theme
{
    m_Theme = std::move(_theme);
    self.needsDisplay = true;
}

- (NSBackgroundStyle)interiorBackgroundStyle
{
    return (self.selected && self.emphasized && self.selectionHighlightStyle != NSTableViewSelectionHighlightStyleNone)
               ? NSBackgroundStyleEmphasized
               : NSBackgroundStyleNormal;
}

- (void)syncCellBackgroundStyles
{
    const NSBackgroundStyle style = self.interiorBackgroundStyle;
    for( NSView *subview in self.subviews ) {
        if( [subview isKindOfClass:NSTableCellView.class] )
            static_cast<NSTableCellView *>(subview).backgroundStyle = style;
    }
}

- (void)setSelected:(BOOL)_selected
{
    [super setSelected:_selected];
    [self syncCellBackgroundStyles];
}

- (void)setEmphasized:(BOOL)_emphasized
{
    [super setEmphasized:_emphasized];
    [self syncCellBackgroundStyles];
}

- (void)setSelectionHighlightStyle:(NSTableViewSelectionHighlightStyle)_style
{
    [super setSelectionHighlightStyle:_style];
    [self syncCellBackgroundStyles];
}

- (void)didAddSubview:(NSView *)_subview
{
    [super didAddSubview:_subview];
    if( [_subview isKindOfClass:NSTableCellView.class] )
        static_cast<NSTableCellView *>(_subview).backgroundStyle = self.interiorBackgroundStyle;
}

- (void)drawBackgroundInRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    const auto theme = m_Theme;
    if( !theme )
        return;
    const bool is_dark = ThemeIsDark(*theme);
    NSColor *bg = self.oddRow ? theme->FilePanelsListRegularOddRowBackgroundColor()
                              : theme->FilePanelsListRegularEvenRowBackgroundColor();
    [bg setFill];
    NSRectFill(self.bounds);

    if( self.itemStatus == CollectedItemStatus::Missing ) {
        [MissingTintColor(is_dark) setFill];
        NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
    }
    else if( self.itemStatus == CollectedItemStatus::Unmounted ) {
        [UnmountedTintColor(is_dark) setFill];
        NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
    }

    if( self.flashHighlighted ) {
        NSColor *const accent = theme->FilePanelsGeneralDropBorderColor() ?: NSColor.controlAccentColor;
        [[accent colorWithAlphaComponent:0.22] setFill];
        NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
    }
}

- (void)drawSelectionInRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    if( self.selectionHighlightStyle == NSTableViewSelectionHighlightStyleNone )
        return;
    const auto theme = m_Theme;
    const bool is_key = self.emphasized;
    NSColor *sel = nil;
    if( theme ) {
        sel = is_key ? theme->FilePanelsListFocusedActiveRowBackgroundColor()
                     : theme->FilePanelsListFocusedInactiveRowBackgroundColor();
    }
    if( sel == nil )
        sel = [NSColor.selectedContentBackgroundColor colorWithAlphaComponent:is_key ? 0.35 : 0.22];
    [sel setFill];
    NSRectFill(self.bounds);

    if( self.itemStatus == CollectedItemStatus::Missing ) {
        [[NSColor.systemRedColor colorWithAlphaComponent:0.16] setFill];
        NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
    }
}

@end

// ============================================================================
// NCFileCollectorTableView — keyboard shortcuts + drag-out hook
// ============================================================================

@interface NCFileCollectorTableView : NSTableView
@property(nonatomic, readonly) NSInteger hoveredRow;
@property(nonatomic, copy) bool (^onKeyEvent)(NSEvent *event);
@property(nonatomic, copy) void (^onDragRow)(NSInteger row, NSEvent *event);
@property(nonatomic, copy) void (^onDragExited)();
- (void)setHoveredRow:(NSInteger)_candidate;
- (void)clearHoveredRow;
- (void)updateHoveredRowFromCurrentMouse;
- (void)syncCell:(NCFileCollectorRowCellView *)_cell forRow:(NSInteger)_row;
@end

@implementation NCFileCollectorTableView {
    NSTrackingArea *m_HoverTrackingArea;
    NSInteger m_HoveredRow;
    __weak NCFileCollectorRowCellView *m_HoveredCell;
    bool m_LiveScrolling;
    id m_WindowResignObserver;
    id m_BoundsChangeObserver;
    id m_WillStartLiveScrollObserver;
    id m_DidEndLiveScrollObserver;
}

@synthesize onKeyEvent;
@synthesize onDragRow;
@synthesize onDragExited;

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self )
        m_HoveredRow = -1;
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)_coder
{
    self = [super initWithCoder:_coder];
    if( self )
        m_HoveredRow = -1;
    return self;
}

- (void)dealloc
{
    [self detachHoverObservers];
}

- (NSInteger)hoveredRow
{
    return m_HoveredRow;
}

- (void)detachHoverObservers
{
    NSNotificationCenter *const nc = NSNotificationCenter.defaultCenter;
    if( m_WindowResignObserver != nil ) {
        [nc removeObserver:m_WindowResignObserver];
        m_WindowResignObserver = nil;
    }
    if( m_BoundsChangeObserver != nil ) {
        [nc removeObserver:m_BoundsChangeObserver];
        m_BoundsChangeObserver = nil;
    }
    if( m_WillStartLiveScrollObserver != nil ) {
        [nc removeObserver:m_WillStartLiveScrollObserver];
        m_WillStartLiveScrollObserver = nil;
    }
    if( m_DidEndLiveScrollObserver != nil ) {
        [nc removeObserver:m_DidEndLiveScrollObserver];
        m_DidEndLiveScrollObserver = nil;
    }
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    [self detachHoverObservers];
    m_LiveScrolling = false;
    [self clearHoveredRow];

    NSNotificationCenter *const nc = NSNotificationCenter.defaultCenter;
    __weak NCFileCollectorTableView *weak_self = self;

    if( NSWindow *const window = self.window ) {
        m_WindowResignObserver = [nc addObserverForName:NSWindowDidResignKeyNotification
                                                 object:window
                                                  queue:NSOperationQueue.mainQueue
                                             usingBlock:^(NSNotification *) {
                                               if( NCFileCollectorTableView *const me = weak_self )
                                                   [me clearHoveredRow];
                                             }];
    }

    if( NSScrollView *const scroll = self.enclosingScrollView ) {
        NSClipView *const clip = scroll.contentView;
        if( clip != nil ) {
            clip.postsBoundsChangedNotifications = true;
            m_BoundsChangeObserver = [nc addObserverForName:NSViewBoundsDidChangeNotification
                                                     object:clip
                                                      queue:NSOperationQueue.mainQueue
                                                 usingBlock:^(NSNotification *) {
                                                   if( NCFileCollectorTableView *const me = weak_self ) {
                                                       if( !me->m_LiveScrolling )
                                                           [me updateHoveredRowFromCurrentMouse];
                                                   }
                                                 }];
        }
        m_WillStartLiveScrollObserver = [nc addObserverForName:NSScrollViewWillStartLiveScrollNotification
                                                        object:scroll
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *) {
                                                      if( NCFileCollectorTableView *const me = weak_self ) {
                                                          me->m_LiveScrolling = true;
                                                          [me clearHoveredRow];
                                                      }
                                                    }];
        m_DidEndLiveScrollObserver = [nc addObserverForName:NSScrollViewDidEndLiveScrollNotification
                                                     object:scroll
                                                      queue:NSOperationQueue.mainQueue
                                                 usingBlock:^(NSNotification *) {
                                                   if( NCFileCollectorTableView *const me = weak_self ) {
                                                       me->m_LiveScrolling = false;
                                                       [me updateHoveredRowFromCurrentMouse];
                                                   }
                                                 }];
    }
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_HoverTrackingArea != nil )
        [self removeTrackingArea:m_HoverTrackingArea];
    const NSTrackingAreaOptions opts =
        NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    m_HoverTrackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:m_HoverTrackingArea];
    if( m_LiveScrolling )
        [self clearHoveredRow];
    else
        [self updateHoveredRowFromCurrentMouse];
}

- (void)updateHoveredRowFromWindowPoint:(NSPoint)_window_point
{
    if( m_LiveScrolling || self.window == nil || !self.window.isKeyWindow || self.hiddenOrHasHiddenAncestor ) {
        [self clearHoveredRow];
        return;
    }
    const NSPoint pt = [self convertPoint:_window_point fromView:nil];
    if( !NSPointInRect(pt, self.visibleRect) ) {
        [self clearHoveredRow];
        return;
    }
    [self setHoveredRow:[self rowAtPoint:pt]];
}

- (void)updateHoveredRowFromCurrentMouse
{
    if( self.window == nil ) {
        [self clearHoveredRow];
        return;
    }
    [self updateHoveredRowFromWindowPoint:self.window.mouseLocationOutsideOfEventStream];
}

- (void)clearHoveredRow
{
    [self setHoveredRow:-1];
}

- (void)setHoveredRow:(NSInteger)_candidate
{
    NCFileCollectorRowCellView *next_cell = nil;
    NSInteger effective_row = -1;
    if( _candidate >= 0 && _candidate < self.numberOfRows ) {
        NSView *const view = [self viewAtColumn:0 row:_candidate makeIfNecessary:false];
        if( [view isKindOfClass:NCFileCollectorRowCellView.class] ) {
            next_cell = static_cast<NCFileCollectorRowCellView *>(view);
            effective_row = _candidate;
        }
    }

    if( effective_row == m_HoveredRow && next_cell == m_HoveredCell )
        return;

    if( NCFileCollectorRowCellView *const prev_cell = m_HoveredCell ) {
        if( prev_cell != next_cell )
            [prev_cell setRowHovered:false];
    }
    if( m_HoveredRow >= 0 && m_HoveredRow != effective_row && m_HoveredRow < self.numberOfRows ) {
        NSView *const old_view = [self viewAtColumn:0 row:m_HoveredRow makeIfNecessary:false];
        if( [old_view isKindOfClass:NCFileCollectorRowCellView.class] && old_view != next_cell )
            [static_cast<NCFileCollectorRowCellView *>(old_view) setRowHovered:false];
    }

    m_HoveredRow = effective_row;
    m_HoveredCell = next_cell;
    if( next_cell != nil )
        [next_cell setRowHovered:true];
}

- (void)syncCell:(NCFileCollectorRowCellView *)_cell forRow:(NSInteger)_row
{
    if( _cell == nil )
        return;
    if( _row == m_HoveredRow ) {
        if( NCFileCollectorRowCellView *const prev_cell = m_HoveredCell ) {
            if( prev_cell != _cell )
                [prev_cell setRowHovered:false];
        }
        m_HoveredCell = _cell;
        [_cell setRowHovered:true];
    }
    else {
        if( m_HoveredCell == _cell )
            m_HoveredCell = nil;
        [_cell setRowHovered:false];
    }
}

- (void)mouseEntered:(NSEvent *)_event
{
    [super mouseEntered:_event];
    [self updateHoveredRowFromWindowPoint:_event.locationInWindow];
}

- (void)mouseMoved:(NSEvent *)_event
{
    [super mouseMoved:_event];
    [self updateHoveredRowFromWindowPoint:_event.locationInWindow];
}

- (void)mouseExited:(NSEvent *)_event
{
    [super mouseExited:_event];
    [self clearHoveredRow];
}

- (void)rightMouseDown:(NSEvent *)_event
{
    [self clearHoveredRow];
    [super rightMouseDown:_event];
}

- (void)reloadData
{
    [self clearHoveredRow];
    [super reloadData];
    if( !m_LiveScrolling )
        [self updateHoveredRowFromCurrentMouse];
}

- (void)noteNumberOfRowsChanged
{
    [self clearHoveredRow];
    [super noteNumberOfRowsChanged];
    if( !m_LiveScrolling )
        [self updateHoveredRowFromCurrentMouse];
}

- (void)removeRowsAtIndexes:(NSIndexSet *)_indexes withAnimation:(NSTableViewAnimationOptions)_options
{
    [self clearHoveredRow];
    [super removeRowsAtIndexes:_indexes withAnimation:_options];
    if( !m_LiveScrolling )
        [self updateHoveredRowFromCurrentMouse];
}

- (void)insertRowsAtIndexes:(NSIndexSet *)_indexes withAnimation:(NSTableViewAnimationOptions)_options
{
    [self clearHoveredRow];
    [super insertRowsAtIndexes:_indexes withAnimation:_options];
    if( !m_LiveScrolling )
        [self updateHoveredRowFromCurrentMouse];
}

- (void)keyDown:(NSEvent *)_event
{
    if( self.onKeyEvent && self.onKeyEvent(_event) )
        return;
    [super keyDown:_event];
}

- (void)mouseDown:(NSEvent *)_event
{
    [self.window makeFirstResponder:self];

    const NSPoint down_pt = [self convertPoint:_event.locationInWindow fromView:nil];
    const NSInteger row = [self rowAtPoint:down_pt];
    if( row < 0 || _event.clickCount >= 2 ) {
        [super mouseDown:_event];
        return;
    }

    // Let clicks on interactive subviews (e.g. hover remove button) go straight through.
    if( NSView *const hit = [self hitTest:[self.superview convertPoint:_event.locationInWindow fromView:nil]] ) {
        if( [hit isKindOfClass:NSControl.class] && hit != self ) {
            [super mouseDown:_event];
            return;
        }
    }

    const NSEventModifierFlags mods = _event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    const bool cmd = (mods & NSEventModifierFlagCommand) != 0;
    const bool shift = (mods & NSEventModifierFlagShift) != 0;
    const bool was_selected = [self isRowSelected:row];
    bool defer_deselect = false;

    if( shift && self.selectedRowIndexes.count > 0 ) {
        const NSUInteger anchor =
            self.selectedRow >= 0 ? static_cast<NSUInteger>(self.selectedRow) : self.selectedRowIndexes.firstIndex;
        const NSUInteger lo = std::min(anchor, static_cast<NSUInteger>(row));
        const NSUInteger hi = std::max(anchor, static_cast<NSUInteger>(row));
        [self selectRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(lo, hi - lo + 1)]
            byExtendingSelection:cmd];
    }
    else if( cmd ) {
        NSMutableIndexSet *const next = [self.selectedRowIndexes mutableCopy];
        if( was_selected )
            [next removeIndex:static_cast<NSUInteger>(row)];
        else
            [next addIndex:static_cast<NSUInteger>(row)];
        [self selectRowIndexes:next byExtendingSelection:false];
    }
    else if( was_selected && self.selectedRowIndexes.count > 1 ) {
        // Finder-style: keep multi-selection intact in case the user is starting a group drag.
        defer_deselect = true;
    }
    else if( !was_selected ) {
        [self selectRowIndexes:[NSIndexSet indexSetWithIndex:static_cast<NSUInteger>(row)] byExtendingSelection:false];
    }

    // Track until mouseUp or drag threshold is crossed.
    while( true ) {
        NSEvent *const next = [self.window nextEventMatchingMask:NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp];
        if( next == nil || next.type == NSEventTypeLeftMouseUp ) {
            if( defer_deselect )
                [self selectRowIndexes:[NSIndexSet indexSetWithIndex:static_cast<NSUInteger>(row)]
                    byExtendingSelection:false];
            break;
        }
        const NSPoint cur_pt = [self convertPoint:next.locationInWindow fromView:nil];
        if( std::hypot(cur_pt.x - down_pt.x, cur_pt.y - down_pt.y) >= kDragThresholdPt ) {
            [self clearHoveredRow];
            if( self.onDragRow )
                self.onDragRow(row, _event);
            break;
        }
    }
}

- (void)draggingExited:(id<NSDraggingInfo>)_sender
{
    [super draggingExited:_sender];
    [self clearHoveredRow];
    if( self.onDragExited )
        self.onDragExited();
}

- (void)draggingEnded:(id<NSDraggingInfo>)_sender
{
    // NSDraggingDestination's draggingEnded: is @optional and not implemented by NSView/NSTableView.
    if( [NSTableView instancesRespondToSelector:@selector(draggingEnded:)] )
        [super draggingEnded:_sender];
    [self clearHoveredRow];
    if( self.onDragExited )
        self.onDragExited();
}

@end

// ============================================================================
// FileCollectorOverlay
// ============================================================================

@interface FileCollectorOverlay () <NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate>
@end

@implementation FileCollectorOverlay {
    std::shared_ptr<FileCollectorStorage> m_Storage;
    nc::vfs::NativeHost *m_NativeHost;
    nc::ThemesManager *m_ThemesManager;
    nc::config::Config *m_Config;
    std::unique_ptr<FileCollectorWatcher> m_Watcher;
    __weak PanelController *m_OwnerPanel;
    __weak NCPanelQLPanelAdaptor *m_PreviewAdaptor;

    // Subscriptions
    nc::base::ObservableBase::ObservationTicket m_StorageCollectionsTicket;
    nc::base::ObservableBase::ObservationTicket m_StorageStatusTicket;
    FileCollectorStorage::PersistenceStatusTicket m_StoragePersistenceTicket;
    nc::base::ObservableBase::ObservationTicket m_ThemeTicket;
    std::array<nc::config::Token, 5> m_QuickSearchConfigTokens;

    // Quick Search config cache (mirrors NCPanelQuickSearch)
    nc::panel::data::TextualFilter::Where m_QuickSearchWhere;
    bool m_QuickSearchSoftFiltering;
    bool m_QuickSearchShowTyping;
    nc::panel::QuickSearch::KeyModif m_QuickSearchModifier;
    NSCharacterSet *m_QuickSearchIgnoreChars;

    // Active drag session state (for internal row reordering vs external drag-out)
    __weak FilesDraggingSource *m_ActiveDragSource;
    std::vector<size_t> m_ActiveDragIndices;
    std::string m_ActiveDragCollectionId;
    std::string m_PendingRenameCollectionId;

    // Snapshot cache for fast filtering and rendering (zero-copy tab snapshot)
    std::vector<CollectionTabSummary> m_TabSummaries;
    std::vector<CollectionTabSummary> m_RenderedTabSummaries;
    std::string m_RenderedActiveId;
    std::shared_ptr<const CollectionTab> m_ActiveTab;
    std::string m_ActiveId;
    std::vector<size_t> m_VisibleIndices; // indices into active CollectionTab::items
    NSString *m_QuickFilterQuery;
    bool m_QuickFilterExplicitInput;
    std::shared_ptr<const CompiledCollectorFilter> m_CompiledFilter;
    std::vector<size_t> m_SoftMatchIndices;
    int m_SoftMatchCursor;
    std::chrono::nanoseconds m_SoftFilterLastAction;
    uint64_t m_SoftTimeoutGen;
    std::chrono::nanoseconds m_LastDiscardByBackspace;
    std::shared_ptr<std::atomic_uint64_t> m_FilterGen;
    NSTimer *m_FilterTimer;
    std::unordered_map<std::string, uint64_t> m_FlashPaths; // path -> generation
    uint64_t m_FlashGen;
    NSCache<NSString *, NSImage *> *m_IconCache;
    NSTimer *m_NoticeTimer;
    NSTimer *m_FlashTimer;

    // UI elements
    NSView *m_TabBar;
    NCFileCollectorTabScrollView *m_TabScrollView;
    NSView *m_TabDocumentView;
    NSStackView *m_TabStackView;
    NSButton *m_OverflowTabsButton;
    NSView *m_OverflowMissingDot;
    NSLayoutConstraint *m_OverflowWidthConstraint;
    NSLayoutConstraint *m_OverflowTrailingConstraint;
    bool m_TabsOverflowing;
    bool m_UpdatingTabBarLayout;
    NSButton *m_AddTabButton;
    NSButton *m_CloseButton;
    NSView *m_QuickFilterBar;
    NSButton *m_SearchMagGlassButton;
    NSTextField *m_QuickFilterField;
    NSTextField *m_QuickFilterMatchesField;
    NSButton *m_QuickFilterClearButton;
    NCFileCollectorSeparatorLine *m_TabSeparator;

    NSView *m_PersistenceBanner;
    NSImageView *m_PersistenceBannerIcon;
    NSTextField *m_PersistenceBannerLabel;
    NCFileCollectorSeparatorLine *m_PersistenceBannerSeparator;
    NSLayoutConstraint *m_PersistenceBannerHeightConstraint;

    NSView *m_NoticeBar;
    NSTextField *m_NoticeLabel;

    NSView *m_ListContainer;
    NCOverlayScrollView *m_ScrollView;
    NCFileCollectorTableView *m_TableView;
    NCFileCollectorEmptyView *m_EmptyView;
    NCFileCollectorDropBorderView *m_DropBorderView;

    NCFileCollectorSeparatorLine *m_FooterSeparator;
    NSView *m_FooterBar;
    NSTextField *m_StatusSummaryLabel;
    NSButton *m_CleanMissingButton;
    NSTextField *m_HintLabel;
    NSButton *m_CopyButton;
    NSButton *m_MoveButton;
    NSButton *m_ClearButton;
}

@synthesize previewAdaptor = m_PreviewAdaptor;

- (instancetype)initWithFrame:(NSRect)_frame
                      storage:(std::shared_ptr<FileCollectorStorage>)_storage
                   nativeHost:(nc::vfs::NativeHost &)_native_host
                themesManager:(nc::ThemesManager &)_themes_manager
                       config:(nc::config::Config &)_config
{
    self = [super initWithFrame:_frame];
    if( self ) {
        m_Storage = std::move(_storage);
        m_NativeHost = &_native_host;
        m_ThemesManager = &_themes_manager;
        m_Config = &_config;
        m_Watcher = std::make_unique<FileCollectorWatcher>(*m_Storage);
        m_QuickSearchWhere = nc::panel::data::TextualFilter::Anywhere;
        m_QuickSearchSoftFiltering = false;
        m_QuickSearchShowTyping = true;
        m_QuickSearchModifier = nc::panel::QuickSearch::KeyModif::WithoutModif;
        m_QuickFilterQuery = nil;
        m_QuickFilterExplicitInput = false;
        m_SoftMatchCursor = 0;
        m_SoftFilterLastAction = std::chrono::nanoseconds{0};
        m_SoftTimeoutGen = 0;
        m_LastDiscardByBackspace = std::chrono::nanoseconds{0};
        m_FilterGen = std::make_shared<std::atomic_uint64_t>(0);
        m_FlashGen = 0;
        m_IconCache = [[NSCache alloc] init];
        m_IconCache.countLimit = 512;

        self.wantsLayer = true;
        [self buildUI];
        [self registerForDraggedTypes:@[FilesDraggingSource.privateDragUTI, FilesDraggingSource.fileURLsDragUTI]];

        __weak FileCollectorOverlay *weak_self = self;
        m_StorageCollectionsTicket = m_Storage->ObserveChanges(
            FileCollectorStorage::CollectionsChanged | FileCollectorStorage::ActiveCollectionChanged, [weak_self] {
                dispatch_to_main_queue([weak_self] {
                    if( FileCollectorOverlay *const me = weak_self )
                        [me handleCollectionsChanged];
                });
            });

        m_StorageStatusTicket = m_Storage->ObserveChanges(FileCollectorStorage::ItemsStatusChanged, [weak_self] {
            dispatch_to_main_queue([weak_self] {
                if( FileCollectorOverlay *const me = weak_self )
                    [me reloadAll];
            });
        });

        m_StoragePersistenceTicket = m_Storage->ObservePersistenceStatus([weak_self](bool /*_failed*/) {
            dispatch_to_main_queue([weak_self] {
                if( FileCollectorOverlay *const me = weak_self )
                    [me updatePersistenceBanner];
            });
        });

        m_ThemeTicket = m_ThemesManager->ObserveChanges(nc::ThemesManager::Notifications::FilePanelsList |
                                                            nc::ThemesManager::Notifications::FilePanelsGeneral |
                                                            nc::ThemesManager::Notifications::Appearance,
                                                        [weak_self] {
                                                            dispatch_to_main_queue([weak_self] {
                                                                if( FileCollectorOverlay *const me = weak_self )
                                                                    [me applyTheme];
                                                            });
                                                        });

        auto observe_qs = [&](std::string_view _path) {
            return m_Config->Observe(_path, [weak_self] {
                dispatch_to_main_queue([weak_self] {
                    if( FileCollectorOverlay *const me = weak_self )
                        [me handleQuickSearchConfigChanged];
                });
            });
        };
        m_QuickSearchConfigTokens[0] = observe_qs(nc::panel::QuickSearch::g_ConfigWhereToFind);
        m_QuickSearchConfigTokens[1] = observe_qs(nc::panel::QuickSearch::g_ConfigIsSoftFiltering);
        m_QuickSearchConfigTokens[2] = observe_qs(nc::panel::QuickSearch::g_ConfigTypingView);
        m_QuickSearchConfigTokens[3] = observe_qs(nc::panel::QuickSearch::g_ConfigKeyOption);
        m_QuickSearchConfigTokens[4] = observe_qs(nc::panel::QuickSearch::g_ConfigIgnoreCharacters);
        [self loadQuickSearchConfig];

        [self applyTheme];
        [self reloadAll];
    }
    return self;
}

- (void)dealloc
{
    m_FilterGen->fetch_add(1, std::memory_order_acq_rel);
    [m_NoticeTimer invalidate];
    [m_FlashTimer invalidate];
    [m_FilterTimer invalidate];
    m_Watcher.reset();
}

// ============================================================================
// NCPanelOverlay protocol
// ============================================================================

- (NSString *)overlayIdentifier
{
    return NCPanelOverlayIdentifierFileCollector;
}

- (NSView *)overlayView
{
    return self;
}

- (bool)overlayAcceptsFocus
{
    return true;
}

- (NCPanelOverlayTabSwitchPolicy)overlayTabSwitchPolicy
{
    return NCPanelOverlayTabSwitchFollowOwner;
}

- (bool)overlayProtectsSlotFromTransientOverlays
{
    return false;
}

- (bool)overlaySuspendsForTransientOverlays
{
    return true;
}

- (void)focusOverlay
{
    [self.window makeFirstResponder:m_TableView];
    if( m_TableView.selectedRowIndexes.count == 0 && !m_VisibleIndices.empty() )
        [m_TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
}

- (void)overlayDidAttachToOwner:(PanelController *)_owner onSide:(NCPanelOverlaySide) [[maybe_unused]] _side
{
    m_OwnerPanel = _owner;
    [self reloadAll];
    if( !m_ActiveId.empty() )
        m_Watcher->WatchCollection(m_ActiveId);
}

- (void)overlayDidChangeOwner:(PanelController *)_new_owner
{
    m_OwnerPanel = _new_owner;
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    if( self.window == nil )
        [m_PreviewAdaptor closeIfOwnedBy:self];
}

- (void)overlayDidDetach
{
    [m_PreviewAdaptor closeIfOwnedBy:self];
    [m_TabScrollView stopAutoScroll];
    [m_TableView clearHoveredRow];
    [NCPanelFilenameHoverController.shared hideImmediately];
    ++m_SoftTimeoutGen;
    [m_FilterTimer invalidate];
    m_FilterTimer = nil;
    m_FilterGen->fetch_add(1, std::memory_order_acq_rel);
    m_Watcher->StopWatching();
    m_DropBorderView.active = false;
}

- (void)teardownOverlay
{
    [m_PreviewAdaptor closeIfOwnedBy:self];
    [m_TabScrollView stopAutoScroll];
    [m_TableView clearHoveredRow];
    ++m_SoftTimeoutGen;
    m_FilterGen->fetch_add(1, std::memory_order_acq_rel);
    [m_NoticeTimer invalidate];
    m_NoticeTimer = nil;
    [m_FlashTimer invalidate];
    m_FlashTimer = nil;
    [m_FilterTimer invalidate];
    m_FilterTimer = nil;
    [NCPanelFilenameHoverController.shared hideImmediately];
    m_Watcher->StopWatching();
    m_StorageCollectionsTicket = {};
    m_StorageStatusTicket = {};
    m_StoragePersistenceTicket = {};
    m_ThemeTicket = {};
    m_QuickSearchConfigTokens = {};
    m_PendingRenameCollectionId.clear();
}

// ============================================================================
// UI Construction
// ============================================================================

- (void)buildUI
{
    // 1. Multi-tab bar
    m_TabBar = [[NSView alloc] initWithFrame:NSZeroRect];
    m_TabBar.translatesAutoresizingMaskIntoConstraints = false;
    m_TabBar.wantsLayer = true;
    NSView *const tab_bar = m_TabBar;

    m_TabScrollView = [[NCFileCollectorTabScrollView alloc] initWithFrame:NSZeroRect];
    m_TabScrollView.translatesAutoresizingMaskIntoConstraints = false;
    __weak FileCollectorOverlay *weak_self = self;
    m_TabScrollView.onScrollOffsetChanged = ^{
      if( FileCollectorOverlay *const me = weak_self )
          [me updateOverflowMissingDot];
    };

    m_TabStackView = [[NSStackView alloc] initWithFrame:NSZeroRect];
    m_TabStackView.translatesAutoresizingMaskIntoConstraints = false;
    m_TabStackView.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    m_TabStackView.spacing = 4.0;
    m_TabStackView.alignment = NSLayoutAttributeCenterY;
    m_TabStackView.edgeInsets = NSEdgeInsetsMake(0, 8, 0, 4);
    [m_TabStackView setHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_TabDocumentView = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 0.0, kTabBarHeight)];
    m_TabDocumentView.translatesAutoresizingMaskIntoConstraints = true;
    [m_TabDocumentView addSubview:m_TabStackView];
    [NSLayoutConstraint activateConstraints:@[
        [m_TabStackView.leadingAnchor constraintEqualToAnchor:m_TabDocumentView.leadingAnchor],
        [m_TabStackView.topAnchor constraintEqualToAnchor:m_TabDocumentView.topAnchor],
        [m_TabStackView.bottomAnchor constraintEqualToAnchor:m_TabDocumentView.bottomAnchor],
        [m_TabStackView.heightAnchor constraintEqualToConstant:kTabBarHeight],
    ]];
    m_TabScrollView.documentView = m_TabDocumentView;

    m_OverflowTabsButton =
        MakeCompactIconButton(@"chevron.down", Loc(@"All Collections"), self, @selector(onShowAllCollectionsMenu:));
    m_OverflowTabsButton.hidden = true;
    m_OverflowMissingDot = [[NSView alloc] initWithFrame:NSZeroRect];
    m_OverflowMissingDot.translatesAutoresizingMaskIntoConstraints = false;
    m_OverflowMissingDot.wantsLayer = true;
    m_OverflowMissingDot.layer.cornerRadius = 2.5;
    m_OverflowMissingDot.hidden = true;
    [m_OverflowTabsButton addSubview:m_OverflowMissingDot];
    [NSLayoutConstraint activateConstraints:@[
        [m_OverflowMissingDot.trailingAnchor constraintEqualToAnchor:m_OverflowTabsButton.trailingAnchor constant:-2.0],
        [m_OverflowMissingDot.topAnchor constraintEqualToAnchor:m_OverflowTabsButton.topAnchor constant:2.0],
        [m_OverflowMissingDot.widthAnchor constraintEqualToConstant:5.0],
        [m_OverflowMissingDot.heightAnchor constraintEqualToConstant:5.0],
    ]];

    m_AddTabButton = MakeCompactIconButton(@"plus", Loc(@"New Collection"), self, @selector(onCreateCollection:));
    m_CloseButton = MakeCompactIconButton(@"xmark", Loc(@"Hide File Collector"), self, @selector(onCloseOverlay:));

    // Inline quick-filter bar overlaying the tab bar when filtering (mirrors NCPanelViewHeader)
    m_QuickFilterBar = [[NSView alloc] initWithFrame:NSZeroRect];
    m_QuickFilterBar.translatesAutoresizingMaskIntoConstraints = false;
    m_QuickFilterBar.hidden = true;
    NSView *const qf_bar = m_QuickFilterBar;

    m_SearchMagGlassButton = [[NSButton alloc] initWithFrame:NSZeroRect];
    m_SearchMagGlassButton.translatesAutoresizingMaskIntoConstraints = false;
    m_SearchMagGlassButton.image = [NSImage imageWithSystemSymbolName:@"magnifyingglass" accessibilityDescription:nil];
    m_SearchMagGlassButton.imageScaling = NSImageScaleProportionallyDown;
    m_SearchMagGlassButton.refusesFirstResponder = true;
    m_SearchMagGlassButton.bordered = false;
    m_SearchMagGlassButton.enabled = false;

    m_QuickFilterField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    m_QuickFilterField.translatesAutoresizingMaskIntoConstraints = false;
    m_QuickFilterField.stringValue = @"";
    m_QuickFilterField.placeholderString = Loc(@"Filter items…");
    m_QuickFilterField.bordered = false;
    m_QuickFilterField.bezeled = false;
    m_QuickFilterField.editable = true;
    m_QuickFilterField.drawsBackground = false;
    m_QuickFilterField.lineBreakMode = NSLineBreakByTruncatingHead;
    m_QuickFilterField.maximumNumberOfLines = 1;
    m_QuickFilterField.alignment = NSTextAlignmentCenter;
    m_QuickFilterField.focusRingType = NSFocusRingTypeNone;
    m_QuickFilterField.delegate = self;
    [m_QuickFilterField setContentHuggingPriority:NSLayoutPriorityDefaultLow
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_QuickFilterMatchesField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    m_QuickFilterMatchesField.translatesAutoresizingMaskIntoConstraints = false;
    m_QuickFilterMatchesField.stringValue = @"";
    m_QuickFilterMatchesField.bordered = false;
    m_QuickFilterMatchesField.editable = false;
    m_QuickFilterMatchesField.drawsBackground = false;
    m_QuickFilterMatchesField.lineBreakMode = NSLineBreakByTruncatingHead;
    m_QuickFilterMatchesField.maximumNumberOfLines = 1;
    m_QuickFilterMatchesField.alignment = NSTextAlignmentRight;
    [m_QuickFilterMatchesField setContentHuggingPriority:NSLayoutPriorityRequired
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_QuickFilterMatchesField setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                                        forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_QuickFilterClearButton = [[NSButton alloc] initWithFrame:NSZeroRect];
    m_QuickFilterClearButton.translatesAutoresizingMaskIntoConstraints = false;
    m_QuickFilterClearButton.image = [NSImage imageWithSystemSymbolName:@"xmark.circle.fill"
                                               accessibilityDescription:nil];
    m_QuickFilterClearButton.imageScaling = NSImageScaleProportionallyDown;
    m_QuickFilterClearButton.refusesFirstResponder = true;
    m_QuickFilterClearButton.bordered = false;
    m_QuickFilterClearButton.target = self;
    m_QuickFilterClearButton.action = @selector(onQuickFilterClear:);

    [qf_bar addSubview:m_SearchMagGlassButton];
    [qf_bar addSubview:m_QuickFilterField];
    [qf_bar addSubview:m_QuickFilterMatchesField];
    [qf_bar addSubview:m_QuickFilterClearButton];

    [tab_bar addSubview:m_TabScrollView];
    [tab_bar addSubview:m_OverflowTabsButton];
    [tab_bar addSubview:m_AddTabButton];
    [tab_bar addSubview:m_CloseButton];
    [tab_bar addSubview:qf_bar];

    m_TabSeparator = [[NCFileCollectorSeparatorLine alloc] initWithFrame:NSZeroRect];
    m_TabSeparator.translatesAutoresizingMaskIntoConstraints = false;

    // Persistent warning banner for unreadable storage file or disk write failures (hidden when healthy)
    m_PersistenceBanner = [[NSView alloc] initWithFrame:NSZeroRect];
    m_PersistenceBanner.translatesAutoresizingMaskIntoConstraints = false;
    m_PersistenceBanner.wantsLayer = true;
    m_PersistenceBanner.layer.masksToBounds = true;
    m_PersistenceBanner.hidden = true;

    m_PersistenceBannerIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    m_PersistenceBannerIcon.translatesAutoresizingMaskIntoConstraints = false;
    m_PersistenceBannerIcon.imageScaling = NSImageScaleProportionallyDown;
    NSImageSymbolConfiguration *const warn_cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:11.0 weight:NSFontWeightSemibold];
    m_PersistenceBannerIcon.image = [[NSImage imageWithSystemSymbolName:@"exclamationmark.triangle.fill"
                                               accessibilityDescription:nil] imageWithSymbolConfiguration:warn_cfg];

    m_PersistenceBannerLabel = [NSTextField labelWithString:@""];
    m_PersistenceBannerLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_PersistenceBannerLabel.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    m_PersistenceBannerLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    m_PersistenceBannerLabel.maximumNumberOfLines = 1;
    [m_PersistenceBannerLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                       forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_PersistenceBannerSeparator = [[NCFileCollectorSeparatorLine alloc] initWithFrame:NSZeroRect];
    m_PersistenceBannerSeparator.translatesAutoresizingMaskIntoConstraints = false;

    [m_PersistenceBanner addSubview:m_PersistenceBannerIcon];
    [m_PersistenceBanner addSubview:m_PersistenceBannerLabel];
    [m_PersistenceBanner addSubview:m_PersistenceBannerSeparator];

    // Transient notice bar (hidden by default)
    m_NoticeBar = [[NSView alloc] initWithFrame:NSZeroRect];
    m_NoticeBar.translatesAutoresizingMaskIntoConstraints = false;
    m_NoticeBar.wantsLayer = true;
    m_NoticeBar.hidden = true;

    m_NoticeLabel = [NSTextField labelWithString:@""];
    m_NoticeLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_NoticeLabel.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    m_NoticeLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [m_NoticeBar addSubview:m_NoticeLabel];

    // 3. List container
    m_ListContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    m_ListContainer.translatesAutoresizingMaskIntoConstraints = false;

    m_ScrollView = [[NCOverlayScrollView alloc] initWithFrame:NSZeroRect];
    m_ScrollView.translatesAutoresizingMaskIntoConstraints = false;
    m_ScrollView.drawsBackground = true;
    m_ScrollView.borderType = NSNoBorder;
    m_ScrollView.hasVerticalScroller = true;
    m_ScrollView.hasHorizontalScroller = false;
    m_ScrollView.autohidesScrollers = true;

    m_TableView = [[NCFileCollectorTableView alloc] initWithFrame:NSZeroRect];
    m_TableView.style = NSTableViewStylePlain;
    m_TableView.headerView = nil;
    m_TableView.rowHeight = kRowHeight;
    m_TableView.intercellSpacing = NSMakeSize(0, 0);
    m_TableView.allowsMultipleSelection = true;
    m_TableView.allowsEmptySelection = true;
    m_TableView.focusRingType = NSFocusRingTypeNone;
    m_TableView.dataSource = self;
    m_TableView.delegate = self;
    m_TableView.target = self;
    m_TableView.doubleAction = @selector(onRowDoubleClick:);
    m_TableView.draggingDestinationFeedbackStyle = NSTableViewDraggingDestinationFeedbackStyleGap;
    [m_TableView registerForDraggedTypes:@[FilesDraggingSource.privateDragUTI, FilesDraggingSource.fileURLsDragUTI]];

    NSTableColumn *const col = [[NSTableColumn alloc] initWithIdentifier:@"item"];
    col.resizingMask = NSTableColumnAutoresizingMask;
    [m_TableView addTableColumn:col];
    m_TableView.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;

    m_TableView.onKeyEvent = ^bool(NSEvent *_event) {
      FileCollectorOverlay *const me = weak_self;
      return me != nil && [me handleTableKeyEvent:_event];
    };
    m_TableView.onDragRow = ^(NSInteger _row, NSEvent *_event) {
      if( FileCollectorOverlay *const me = weak_self )
          [me beginDragFromRow:_row event:_event];
    };
    m_TableView.onDragExited = ^{
      if( FileCollectorOverlay *const me = weak_self )
          me->m_DropBorderView.active = false;
    };

    m_TableView.menu = [self buildTableContextMenu];
    m_ScrollView.documentView = m_TableView;

    m_EmptyView = [[NCFileCollectorEmptyView alloc] initWithFrame:NSZeroRect];
    m_DropBorderView = [[NCFileCollectorDropBorderView alloc] initWithFrame:NSZeroRect];
    m_DropBorderView.translatesAutoresizingMaskIntoConstraints = false;
    m_DropBorderView.hidden = true;

    [m_ListContainer addSubview:m_ScrollView];
    [m_ListContainer addSubview:m_EmptyView];
    [m_ListContainer addSubview:m_NoticeBar];
    [m_ListContainer addSubview:m_DropBorderView];

    // 4. Footer bar
    m_FooterSeparator = [[NCFileCollectorSeparatorLine alloc] initWithFrame:NSZeroRect];
    m_FooterSeparator.translatesAutoresizingMaskIntoConstraints = false;

    m_FooterBar = [[NSView alloc] initWithFrame:NSZeroRect];
    m_FooterBar.translatesAutoresizingMaskIntoConstraints = false;
    m_FooterBar.wantsLayer = true;
    NSView *const footer_bar = m_FooterBar;

    m_StatusSummaryLabel = [NSTextField labelWithString:@""];
    m_StatusSummaryLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_StatusSummaryLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular];
    m_StatusSummaryLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [m_StatusSummaryLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                   forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_CleanMissingButton = [NSButton buttonWithTitle:@"" target:self action:@selector(onCleanMissing:)];
    m_CleanMissingButton.translatesAutoresizingMaskIntoConstraints = false;
    m_CleanMissingButton.bezelStyle = NSBezelStyleRecessed;
    m_CleanMissingButton.bordered = true;
    m_CleanMissingButton.controlSize = NSControlSizeSmall;
    m_CleanMissingButton.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    m_CleanMissingButton.hidden = true;
    [m_CleanMissingButton setContentHuggingPriority:NSLayoutPriorityRequired
                                     forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_CleanMissingButton setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                                   forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_HintLabel = [NSTextField labelWithString:Loc(@"Drag: Copy · ⌘ Move")];
    m_HintLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_HintLabel.font = [NSFont systemFontOfSize:10.5];
    m_HintLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [m_HintLabel setContentCompressionResistancePriority:NSLayoutPriorityFittingSizeCompression
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_CopyButton = MakeFooterButton(Loc(@"Copy →"), self, @selector(onCopyToOpposite:));
    m_MoveButton = MakeFooterButton(Loc(@"Move →"), self, @selector(onMoveToOpposite:));
    m_ClearButton = [[NCDestructiveButton alloc] initWithTitle:Loc(@"Clear")
                                                   controlSize:NSControlSizeSmall
                                                        target:self
                                                        action:@selector(onClearCollection:)];
    [m_ClearButton setContentHuggingPriority:NSLayoutPriorityRequired
                              forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_ClearButton setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                            forOrientation:NSLayoutConstraintOrientationHorizontal];

    [footer_bar addSubview:m_StatusSummaryLabel];
    [footer_bar addSubview:m_CleanMissingButton];
    [footer_bar addSubview:m_HintLabel];
    [footer_bar addSubview:m_CopyButton];
    [footer_bar addSubview:m_MoveButton];
    [footer_bar addSubview:m_ClearButton];

    [self addSubview:tab_bar];
    [self addSubview:m_TabSeparator];
    [self addSubview:m_PersistenceBanner];
    [self addSubview:m_ListContainer];
    [self addSubview:m_FooterSeparator];
    [self addSubview:footer_bar];

    m_OverflowWidthConstraint = [m_OverflowTabsButton.widthAnchor constraintEqualToConstant:0.0];
    m_OverflowTrailingConstraint =
        [m_OverflowTabsButton.trailingAnchor constraintEqualToAnchor:m_AddTabButton.leadingAnchor constant:0.0];
    m_PersistenceBannerHeightConstraint = [m_PersistenceBanner.heightAnchor constraintEqualToConstant:0.0];

    [NSLayoutConstraint activateConstraints:@[
        // Tab bar
        [tab_bar.topAnchor constraintEqualToAnchor:self.topAnchor],
        [tab_bar.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [tab_bar.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [tab_bar.heightAnchor constraintEqualToConstant:kTabBarHeight],

        [m_TabScrollView.leadingAnchor constraintEqualToAnchor:tab_bar.leadingAnchor],
        [m_TabScrollView.topAnchor constraintEqualToAnchor:tab_bar.topAnchor],
        [m_TabScrollView.bottomAnchor constraintEqualToAnchor:tab_bar.bottomAnchor],
        [m_TabScrollView.trailingAnchor constraintEqualToAnchor:m_OverflowTabsButton.leadingAnchor
                                                       constant:-kTabOverflowSpacing],

        [m_OverflowTabsButton.centerYAnchor constraintEqualToAnchor:tab_bar.centerYAnchor],
        m_OverflowTrailingConstraint,
        m_OverflowWidthConstraint,
        [m_OverflowTabsButton.heightAnchor constraintEqualToConstant:kTabOverflowButtonSize],

        [m_AddTabButton.centerYAnchor constraintEqualToAnchor:tab_bar.centerYAnchor],
        [m_AddTabButton.trailingAnchor constraintEqualToAnchor:m_CloseButton.leadingAnchor constant:-4.0],
        [m_AddTabButton.widthAnchor constraintEqualToConstant:22.0],
        [m_AddTabButton.heightAnchor constraintEqualToConstant:22.0],

        [m_CloseButton.centerYAnchor constraintEqualToAnchor:tab_bar.centerYAnchor],
        [m_CloseButton.trailingAnchor constraintEqualToAnchor:tab_bar.trailingAnchor constant:-6.0],
        [m_CloseButton.widthAnchor constraintEqualToConstant:22.0],
        [m_CloseButton.heightAnchor constraintEqualToConstant:22.0],

        // Inline quick-filter bar overlaying tab bar
        [qf_bar.topAnchor constraintEqualToAnchor:tab_bar.topAnchor],
        [qf_bar.bottomAnchor constraintEqualToAnchor:tab_bar.bottomAnchor],
        [qf_bar.leadingAnchor constraintEqualToAnchor:tab_bar.leadingAnchor],
        [qf_bar.trailingAnchor constraintEqualToAnchor:tab_bar.trailingAnchor],

        [m_SearchMagGlassButton.leadingAnchor constraintEqualToAnchor:qf_bar.leadingAnchor constant:6.0],
        [m_SearchMagGlassButton.centerYAnchor constraintEqualToAnchor:qf_bar.centerYAnchor],
        [m_SearchMagGlassButton.widthAnchor constraintEqualToConstant:15.0],
        [m_SearchMagGlassButton.heightAnchor constraintEqualToConstant:15.0],

        [m_QuickFilterField.leadingAnchor constraintEqualToAnchor:m_SearchMagGlassButton.trailingAnchor constant:6.0],
        [m_QuickFilterField.centerYAnchor constraintEqualToAnchor:qf_bar.centerYAnchor],

        [m_QuickFilterMatchesField.leadingAnchor constraintEqualToAnchor:m_QuickFilterField.trailingAnchor
                                                                constant:6.0],
        [m_QuickFilterMatchesField.centerYAnchor constraintEqualToAnchor:qf_bar.centerYAnchor],

        [m_QuickFilterClearButton.leadingAnchor constraintEqualToAnchor:m_QuickFilterMatchesField.trailingAnchor
                                                               constant:6.0],
        [m_QuickFilterClearButton.trailingAnchor constraintEqualToAnchor:qf_bar.trailingAnchor constant:-8.0],
        [m_QuickFilterClearButton.centerYAnchor constraintEqualToAnchor:qf_bar.centerYAnchor],
        [m_QuickFilterClearButton.widthAnchor constraintEqualToConstant:15.0],
        [m_QuickFilterClearButton.heightAnchor constraintEqualToConstant:15.0],

        [m_TabSeparator.topAnchor constraintEqualToAnchor:tab_bar.bottomAnchor],
        [m_TabSeparator.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_TabSeparator.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_TabSeparator.heightAnchor constraintEqualToConstant:1.0],

        // Persistent persistence-status warning banner
        [m_PersistenceBanner.topAnchor constraintEqualToAnchor:m_TabSeparator.bottomAnchor],
        [m_PersistenceBanner.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_PersistenceBanner.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        m_PersistenceBannerHeightConstraint,

        [m_PersistenceBannerIcon.leadingAnchor constraintEqualToAnchor:m_PersistenceBanner.leadingAnchor constant:10.0],
        [m_PersistenceBannerIcon.centerYAnchor constraintEqualToAnchor:m_PersistenceBanner.centerYAnchor],
        [m_PersistenceBannerIcon.widthAnchor constraintEqualToConstant:13.0],
        [m_PersistenceBannerIcon.heightAnchor constraintEqualToConstant:13.0],

        [m_PersistenceBannerLabel.leadingAnchor constraintEqualToAnchor:m_PersistenceBannerIcon.trailingAnchor
                                                               constant:6.0],
        [m_PersistenceBannerLabel.trailingAnchor constraintEqualToAnchor:m_PersistenceBanner.trailingAnchor
                                                                constant:-10.0],
        [m_PersistenceBannerLabel.centerYAnchor constraintEqualToAnchor:m_PersistenceBanner.centerYAnchor],

        [m_PersistenceBannerSeparator.leadingAnchor constraintEqualToAnchor:m_PersistenceBanner.leadingAnchor],
        [m_PersistenceBannerSeparator.trailingAnchor constraintEqualToAnchor:m_PersistenceBanner.trailingAnchor],
        [m_PersistenceBannerSeparator.bottomAnchor constraintEqualToAnchor:m_PersistenceBanner.bottomAnchor],
        [m_PersistenceBannerSeparator.heightAnchor constraintEqualToConstant:1.0],

        // List container
        [m_ListContainer.topAnchor constraintEqualToAnchor:m_PersistenceBanner.bottomAnchor],
        [m_ListContainer.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_ListContainer.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_ListContainer.bottomAnchor constraintEqualToAnchor:m_FooterSeparator.topAnchor],

        [m_ScrollView.topAnchor constraintEqualToAnchor:m_ListContainer.topAnchor],
        [m_ScrollView.leadingAnchor constraintEqualToAnchor:m_ListContainer.leadingAnchor],
        [m_ScrollView.trailingAnchor constraintEqualToAnchor:m_ListContainer.trailingAnchor],
        [m_ScrollView.bottomAnchor constraintEqualToAnchor:m_ListContainer.bottomAnchor],

        [m_EmptyView.topAnchor constraintEqualToAnchor:m_ListContainer.topAnchor],
        [m_EmptyView.leadingAnchor constraintEqualToAnchor:m_ListContainer.leadingAnchor],
        [m_EmptyView.trailingAnchor constraintEqualToAnchor:m_ListContainer.trailingAnchor],
        [m_EmptyView.bottomAnchor constraintEqualToAnchor:m_ListContainer.bottomAnchor],

        [m_NoticeBar.leadingAnchor constraintEqualToAnchor:m_ListContainer.leadingAnchor constant:10.0],
        [m_NoticeBar.trailingAnchor constraintLessThanOrEqualToAnchor:m_ListContainer.trailingAnchor constant:-10.0],
        [m_NoticeBar.bottomAnchor constraintEqualToAnchor:m_ListContainer.bottomAnchor constant:-10.0],
        [m_NoticeBar.heightAnchor constraintEqualToConstant:26.0],

        [m_NoticeLabel.leadingAnchor constraintEqualToAnchor:m_NoticeBar.leadingAnchor constant:10.0],
        [m_NoticeLabel.trailingAnchor constraintEqualToAnchor:m_NoticeBar.trailingAnchor constant:-10.0],
        [m_NoticeLabel.centerYAnchor constraintEqualToAnchor:m_NoticeBar.centerYAnchor],

        [m_DropBorderView.topAnchor constraintEqualToAnchor:m_ListContainer.topAnchor],
        [m_DropBorderView.leadingAnchor constraintEqualToAnchor:m_ListContainer.leadingAnchor],
        [m_DropBorderView.trailingAnchor constraintEqualToAnchor:m_ListContainer.trailingAnchor],
        [m_DropBorderView.bottomAnchor constraintEqualToAnchor:m_ListContainer.bottomAnchor],

        // Footer bar
        [m_FooterSeparator.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_FooterSeparator.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_FooterSeparator.bottomAnchor constraintEqualToAnchor:footer_bar.topAnchor],
        [m_FooterSeparator.heightAnchor constraintEqualToConstant:1.0],

        [footer_bar.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [footer_bar.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [footer_bar.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [footer_bar.heightAnchor constraintEqualToConstant:kFooterBarHeight],

        [m_StatusSummaryLabel.leadingAnchor constraintEqualToAnchor:footer_bar.leadingAnchor constant:10.0],
        [m_StatusSummaryLabel.centerYAnchor constraintEqualToAnchor:footer_bar.centerYAnchor],

        [m_CleanMissingButton.leadingAnchor constraintEqualToAnchor:m_StatusSummaryLabel.trailingAnchor constant:8.0],
        [m_CleanMissingButton.centerYAnchor constraintEqualToAnchor:footer_bar.centerYAnchor],
        [m_CleanMissingButton.trailingAnchor constraintLessThanOrEqualToAnchor:m_CopyButton.leadingAnchor
                                                                      constant:-8.0],

        [m_HintLabel.leadingAnchor constraintEqualToAnchor:m_StatusSummaryLabel.trailingAnchor constant:8.0],
        [m_HintLabel.centerYAnchor constraintEqualToAnchor:footer_bar.centerYAnchor],
        [m_HintLabel.trailingAnchor constraintLessThanOrEqualToAnchor:m_CopyButton.leadingAnchor constant:-8.0],

        [m_ClearButton.trailingAnchor constraintEqualToAnchor:footer_bar.trailingAnchor constant:-8.0],
        [m_ClearButton.centerYAnchor constraintEqualToAnchor:footer_bar.centerYAnchor],

        [m_MoveButton.trailingAnchor constraintEqualToAnchor:m_ClearButton.leadingAnchor constant:-4.0],
        [m_MoveButton.centerYAnchor constraintEqualToAnchor:footer_bar.centerYAnchor],

        [m_CopyButton.trailingAnchor constraintEqualToAnchor:m_MoveButton.leadingAnchor constant:-4.0],
        [m_CopyButton.centerYAnchor constraintEqualToAnchor:footer_bar.centerYAnchor],
    ]];
}

- (NSMenu *)buildTableContextMenu
{
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    auto add = [&](NSString *_title, SEL _action) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:_title action:_action keyEquivalent:@""];
        item.target = self;
        [menu addItem:item];
    };
    add(Loc(@"Open"), @selector(onContextOpen:));
    add(Loc(@"Reveal in Opposite Panel"), @selector(onContextReveal:));
    add(NSLocalizedStringFromTable(@"Open in Terminal",
                                   @"FilePanelsContextMenu",
                                   "Menu item title for opening a folder in the default external terminal"),
        @selector(onContextOpenInTerminal:));
    [menu addItem:NSMenuItem.separatorItem];
    add(Loc(@"Copy to Opposite Panel"), @selector(onCopyToOpposite:));
    add(Loc(@"Move to Opposite Panel"), @selector(onMoveToOpposite:));
    [menu addItem:NSMenuItem.separatorItem];
    add(Loc(@"Copy File Paths"), @selector(onContextCopyPaths:));
    add(Loc(@"Remove from Collector"), @selector(onContextRemove:));
    return menu;
}

// ============================================================================
// State & Theme Sync
// ============================================================================

- (void)applyTheme
{
    const auto theme = m_ThemesManager->SelectedTheme();
    if( !theme )
        return;
    const bool is_dark = ThemeIsDark(*theme);
    self.appearance = theme->Appearance();
    [theme->Appearance() performAsCurrentDrawingAppearance:^{
      self.layer.backgroundColor = theme->FilePanelsGeneralOverlayColor().CGColor;
      m_TabBar.layer.backgroundColor =
          (theme->FilePanelsHeaderInactiveBackgroundColor() ?: theme->FilePanelsGeneralOverlayColor()).CGColor;
      m_FooterBar.layer.backgroundColor =
          (theme->FilePanelsFooterInactiveBackgroundColor() ?: theme->FilePanelsGeneralOverlayColor()).CGColor;

      NSColor *const sep = theme->FilePanelsHeaderSeparatorColor() ?: NSColor.separatorColor;
      m_TabSeparator.lineColor = sep;
      m_FooterSeparator.lineColor = theme->FilePanelsFooterSeparatorsColor() ?: sep;

      NSFont *const header_font = theme->FilePanelsHeaderFont() ?: [NSFont systemFontOfSize:12.0];
      NSColor *const header_text = theme->FilePanelsHeaderTextColor() ?: NSColor.labelColor;
      m_QuickFilterField.font = header_font;
      m_QuickFilterField.textColor = header_text;
      m_QuickFilterMatchesField.font = header_font;
      m_QuickFilterMatchesField.textColor = header_text;
      m_SearchMagGlassButton.contentTintColor = header_text;
      m_QuickFilterClearButton.contentTintColor = header_text;

      m_ScrollView.backgroundColor = theme->FilePanelsListRegularEvenRowBackgroundColor();
      m_TableView.backgroundColor = theme->FilePanelsListRegularEvenRowBackgroundColor();
      m_DropBorderView.borderColor = theme->FilePanelsGeneralDropBorderColor() ?: NSColor.controlAccentColor;

      m_OverflowTabsButton.contentTintColor = NSColor.secondaryLabelColor;
      m_OverflowMissingDot.layer.backgroundColor = NSColor.systemRedColor.CGColor;
      m_AddTabButton.contentTintColor = NSColor.secondaryLabelColor;
      m_CloseButton.contentTintColor = NSColor.secondaryLabelColor;
      m_StatusSummaryLabel.textColor = NSColor.secondaryLabelColor;
      m_HintLabel.textColor = NSColor.tertiaryLabelColor;
      m_CleanMissingButton.contentTintColor = NSColor.systemRedColor;

      m_NoticeBar.layer.cornerRadius = 6.0;
      m_NoticeBar.layer.backgroundColor =
          (is_dark ? [NSColor colorWithWhite:0.18 alpha:0.95] : [NSColor colorWithWhite:0.12 alpha:0.90]).CGColor;
      m_NoticeLabel.textColor = NSColor.whiteColor;
    }];

    for( NSView *v in m_TabStackView.arrangedSubviews ) {
        if( NCFileCollectorTabPill *const pill = nc::objc_cast<NCFileCollectorTabPill>(v) )
            [pill setThemeSnapshot:theme];
    }

    [self updatePersistenceBannerAppearance];
    [m_EmptyView applyTheme:*theme];
    if( m_PreviewAdaptor != nil && m_PreviewAdaptor.owner == self )
        [m_PreviewAdaptor applyTheme];
    if( !m_VisibleIndices.empty() )
        [m_TableView reloadData];
}

- (const CollectionTab *)currentTab
{
    return m_ActiveTab.get();
}

- (void)handleCollectionsChanged
{
    [self reloadAll];
    if( self.superview != nil && !m_ActiveId.empty() )
        m_Watcher->WatchCollection(m_ActiveId);
}

- (void)loadQuickSearchConfig
{
    if( m_Config == nullptr )
        return;
    m_QuickSearchWhere =
        nc::panel::data::TextualFilter::WhereFromInt(m_Config->GetInt(nc::panel::QuickSearch::g_ConfigWhereToFind));
    m_QuickSearchSoftFiltering = m_Config->GetBool(nc::panel::QuickSearch::g_ConfigIsSoftFiltering);
    m_QuickSearchShowTyping = m_Config->GetBool(nc::panel::QuickSearch::g_ConfigTypingView);
    m_QuickSearchModifier =
        nc::panel::QuickSearch::KeyModifFromInt(m_Config->GetInt(nc::panel::QuickSearch::g_ConfigKeyOption));
    NSMutableCharacterSet *const set = [NSMutableCharacterSet new];
    NSString *const chars =
        [NSString stringWithUTF8StdString:m_Config->GetString(nc::panel::QuickSearch::g_ConfigIgnoreCharacters)];
    if( chars != nil ) {
        [set addCharactersInString:[chars lowercaseString]];
        [set addCharactersInString:[chars uppercaseString]];
    }
    m_QuickSearchIgnoreChars = set;
}

- (void)handleQuickSearchConfigChanged
{
    [self loadQuickSearchConfig];
    [self clearQuickFilterRestoreFocus:false];
}

- (bool)isIgnoredQuickSearchChar:(NSString *)_character
{
    if( _character.length == 0 || m_QuickSearchIgnoreChars == nil )
        return false;
    return [m_QuickSearchIgnoreChars characterIsMember:[_character characterAtIndex:0]];
}

- (void)updateQuickFilterBarVisibility
{
    const bool show = m_QuickFilterExplicitInput || (m_QuickSearchShowTyping && m_QuickFilterQuery.length > 0);
    m_QuickFilterBar.hidden = !show;
    m_TabScrollView.hidden = show;
    m_OverflowTabsButton.hidden = show || !m_TabsOverflowing;
    m_AddTabButton.hidden = show;
    m_CloseButton.hidden = show;
}

- (void)activateQuickFilterInput
{
    m_QuickFilterExplicitInput = true;
    m_QuickFilterField.stringValue = m_QuickFilterQuery ?: @"";
    [self updateQuickFilterBarVisibility];
    [self.window makeFirstResponder:m_QuickFilterField];
    if( NSText *const editor = m_QuickFilterField.currentEditor )
        [editor selectAll:nil];
}

- (void)onQuickFilterClear:(id) [[maybe_unused]] _sender
{
    [self clearQuickFilterRestoreFocus:true];
}

- (std::string)selectedItemPath
{
    const CollectionTab *const tab = [self currentTab];
    const NSInteger row = m_TableView.selectedRow;
    if( !tab || row < 0 || static_cast<size_t>(row) >= m_VisibleIndices.size() )
        return {};
    const size_t idx = m_VisibleIndices[static_cast<size_t>(row)];
    return idx < tab->items.size() ? tab->items[idx].path : std::string{};
}

- (void)selectRowForPath:(const std::string &)_path
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab || _path.empty() )
        return;
    for( size_t row = 0; row < m_VisibleIndices.size(); ++row ) {
        const size_t idx = m_VisibleIndices[row];
        if( idx < tab->items.size() && tab->items[idx].path == _path ) {
            [m_TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:false];
            [m_TableView scrollRowToVisible:static_cast<NSInteger>(row)];
            return;
        }
    }
}

- (void)scheduleSoftFilterTimeout
{
    const uint64_t gen = ++m_SoftTimeoutGen;
    __weak FileCollectorOverlay *weak_self = self;
    dispatch_to_main_queue_after(
        nc::panel::QuickSearch::g_SoftFilteringTimeout + std::chrono::nanoseconds{1000}, [weak_self, gen] {
            FileCollectorOverlay *const me = weak_self;
            if( me == nil || me->m_SoftTimeoutGen != gen || !me->m_QuickSearchSoftFiltering ||
                me->m_QuickFilterQuery.length == 0 || me->m_QuickFilterExplicitInput )
                return;
            if( me->m_SoftFilterLastAction + nc::panel::QuickSearch::g_SoftFilteringTimeout <= nc::base::machtime() )
                [me clearQuickFilterRestoreFocus:false];
        });
}

- (void)clearQuickFilterRestoreFocus:(bool)_restore_focus
{
    const bool had_filter =
        (m_QuickFilterQuery.length > 0 || m_QuickFilterExplicitInput || !m_SoftMatchIndices.empty());
    const std::string prev_path = [self selectedItemPath];
    [m_FilterTimer invalidate];
    m_FilterTimer = nil;
    ++m_SoftTimeoutGen;
    m_FilterGen->fetch_add(1, std::memory_order_acq_rel);
    m_QuickFilterQuery = nil;
    m_QuickFilterExplicitInput = false;
    m_CompiledFilter.reset();
    m_SoftMatchIndices.clear();
    m_SoftMatchCursor = 0;
    m_QuickFilterField.stringValue = @"";
    m_QuickFilterMatchesField.stringValue = @"";
    [self updateQuickFilterBarVisibility];

    if( had_filter ) {
        [self rebuildVisibleIndices];
        [self updateSummaryAndEmptyState];
        [m_TableView reloadData];
        [self selectRowForPath:prev_path];
        [self updateOwnedPreviewIfVisible];
    }

    if( _restore_focus )
        [self.window makeFirstResponder:m_TableView];
}

- (void)reloadAll
{
    const std::string prev_active_id = m_ActiveId;
    const auto prev_tab = m_ActiveTab;
    ankerl::unordered_dense::set<std::string, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>
        prev_selected_paths;
    if( prev_tab && !prev_active_id.empty() ) {
        NSIndexSet *const sel = m_TableView.selectedRowIndexes;
        for( NSUInteger row = sel.firstIndex; row != NSNotFound; row = [sel indexGreaterThanIndex:row] ) {
            if( row < m_VisibleIndices.size() ) {
                const size_t idx = m_VisibleIndices[row];
                if( idx < prev_tab->items.size() )
                    prev_selected_paths.insert(prev_tab->items[idx].path);
            }
        }
    }

    m_TabSummaries = m_Storage->CollectionSummaries();
    m_ActiveId = m_Storage->ActiveCollectionId();
    m_ActiveTab = m_Storage->ActiveCollectionSnapshot();

    if( !prev_active_id.empty() && prev_active_id != m_ActiveId &&
        (m_QuickFilterQuery.length > 0 || m_QuickFilterExplicitInput) ) {
        [m_FilterTimer invalidate];
        m_FilterTimer = nil;
        ++m_SoftTimeoutGen;
        m_QuickFilterQuery = nil;
        m_QuickFilterExplicitInput = false;
        m_CompiledFilter.reset();
        m_SoftMatchIndices.clear();
        m_SoftMatchCursor = 0;
        m_QuickFilterField.stringValue = @"";
        m_QuickFilterMatchesField.stringValue = @"";
    }

    [self updateQuickFilterBarVisibility];
    [self updatePersistenceBanner];
    [self rebuildTabPills];
    [self rebuildVisibleIndices];
    [self updateSummaryAndEmptyState];
    [m_TableView reloadData];
    if( prev_active_id == m_ActiveId && !prev_selected_paths.empty() ) {
        if( const CollectionTab *const tab = [self currentTab] ) {
            NSMutableIndexSet *const restored = [NSMutableIndexSet indexSet];
            for( size_t row = 0; row < m_VisibleIndices.size(); ++row ) {
                const size_t idx = m_VisibleIndices[row];
                if( idx < tab->items.size() && prev_selected_paths.contains(tab->items[idx].path) )
                    [restored addIndex:row];
            }
            if( ![m_TableView.selectedRowIndexes isEqualToIndexSet:restored] )
                [m_TableView selectRowIndexes:restored byExtendingSelection:false];
        }
    }
    [self updateOwnedPreviewIfVisible];
}

- (void)updateTabBarOverflowLayoutPreservingOffset:(std::optional<CGFloat>)_preserve_offset
                              scrollActiveIntoView:(bool)_scroll_active_into_view
{
    if( m_UpdatingTabBarLayout )
        return;
    m_UpdatingTabBarLayout = true;

    [m_TabStackView layoutSubtreeIfNeeded];
    const CGFloat content_w = std::ceil(m_TabStackView.fittingSize.width);
    const CGFloat tab_bar_w = m_TabBar.bounds.size.width > 0.0 ? m_TabBar.bounds.size.width : self.bounds.size.width;
    const CGFloat full_strip_w = std::max<CGFloat>(0.0, tab_bar_w - kTabFixedTrailingChrome);
    const bool overflowing = (full_strip_w > 0.0) && (content_w > full_strip_w + 0.5);
    m_TabsOverflowing = overflowing;

    const CGFloat target_width = overflowing ? kTabOverflowButtonSize : 0.0;
    const CGFloat target_trailing = overflowing ? -kTabOverflowSpacing : 0.0;
    const bool show_qf = !m_QuickFilterBar.hidden;
    const bool target_hidden = show_qf || !overflowing;
    bool constraints_changed = false;
    if( std::fabs(m_OverflowWidthConstraint.constant - target_width) > 0.1 ) {
        m_OverflowWidthConstraint.constant = target_width;
        constraints_changed = true;
    }
    if( std::fabs(m_OverflowTrailingConstraint.constant - target_trailing) > 0.1 ) {
        m_OverflowTrailingConstraint.constant = target_trailing;
        constraints_changed = true;
    }
    if( m_OverflowTabsButton.hidden != target_hidden )
        m_OverflowTabsButton.hidden = target_hidden;
    if( constraints_changed )
        [m_TabBar layoutSubtreeIfNeeded];

    [m_TabScrollView syncDocumentWidth:content_w height:kTabBarHeight];
    [m_TabDocumentView layoutSubtreeIfNeeded];
    if( _preserve_offset.has_value() )
        [m_TabScrollView scrollToHorizontalOffset:*_preserve_offset];
    if( _scroll_active_into_view ) {
        for( NSView *v in m_TabStackView.arrangedSubviews ) {
            if( NCFileCollectorTabPill *const pill = nc::objc_cast<NCFileCollectorTabPill>(v);
                pill != nil && pill.active ) {
                const NSRect pill_rect = [m_TabDocumentView convertRect:pill.bounds fromView:pill];
                [m_TabScrollView scrollRectToVisibleHorizontally:pill_rect padding:kTabScrollPadding];
                break;
            }
        }
    }
    [self updateOverflowMissingDot];
    m_UpdatingTabBarLayout = false;
}

- (void)updateOverflowMissingDot
{
    if( !m_TabsOverflowing || m_TabDocumentView == nil ) {
        m_OverflowMissingDot.hidden = true;
        return;
    }
    const NSRect vis = m_TabScrollView.contentView.bounds;
    const CGFloat vis_min = NSMinX(vis);
    const CGFloat vis_max = NSMaxX(vis);
    bool has_offscreen_missing = false;
    for( NSView *v in m_TabStackView.arrangedSubviews ) {
        if( NCFileCollectorTabPill *const pill = nc::objc_cast<NCFileCollectorTabPill>(v);
            pill != nil && pill.missingCount > 0 ) {
            const NSRect rect = [m_TabDocumentView convertRect:pill.bounds fromView:pill];
            if( NSMinX(rect) < vis_min - 0.5 || NSMaxX(rect) > vis_max + 0.5 ) {
                has_offscreen_missing = true;
                break;
            }
        }
    }
    m_OverflowMissingDot.hidden = !has_offscreen_missing;
}

- (NSMenu *)buildAllCollectionsMenu
{
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = false;
    for( const auto &summary : m_TabSummaries ) {
        NSString *const name = [NSString stringWithUTF8StdString:summary.title];
        NSString *const count_str =
            summary.missing_count > 0
                ? [NSString stringWithFormat:Loc(@"%zu items (%zu missing)"), summary.item_count, summary.missing_count]
                : [NSString stringWithFormat:@"%zu", summary.item_count];
        NSString *const item_title = [NSString stringWithFormat:@"%@  (%@)", name, count_str];
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:item_title
                                                            action:@selector(onSelectCollectionFromMenu:)
                                                     keyEquivalent:@""];
        item.target = self;
        item.representedObject = [NSString stringWithUTF8StdString:summary.id];
        item.state = (summary.id == m_ActiveId) ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:item];
    }
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *const create_item = [[NSMenuItem alloc] initWithTitle:Loc(@"New Collection")
                                                               action:@selector(onCreateCollection:)
                                                        keyEquivalent:@""];
    create_item.target = self;
    [menu addItem:create_item];
    return menu;
}

- (void)onShowAllCollectionsMenu:(NSButton *)_sender
{
    NSMenu *const menu = [self buildAllCollectionsMenu];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0.0, NSMaxY(_sender.bounds) + 2.0) inView:_sender];
}

- (void)onSelectCollectionFromMenu:(NSMenuItem *)_sender
{
    NSString *const cid = nc::objc_cast<NSString>(_sender.representedObject);
    if( cid != nil )
        m_Storage->SetActiveCollection(cid.UTF8String);
}

- (void)rebuildTabPills
{
    if( m_TabSummaries == m_RenderedTabSummaries && m_ActiveId == m_RenderedActiveId &&
        m_TabStackView.arrangedSubviews.count == m_TabSummaries.size() ) {
        [self updateOverflowMissingDot];
        return;
    }
    const CGFloat prev_scroll_x = m_TabScrollView.contentView.bounds.origin.x;
    const bool active_changed = (m_ActiveId != m_RenderedActiveId);
    m_RenderedTabSummaries = m_TabSummaries;
    m_RenderedActiveId = m_ActiveId;

    for( NSView *v in [m_TabStackView.arrangedSubviews copy] ) {
        [m_TabStackView removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    const bool can_close = m_TabSummaries.size() > 1;
    const auto theme = m_ThemesManager->SelectedTheme();
    __weak FileCollectorOverlay *weak_self = self;
    for( const auto &summary : m_TabSummaries ) {
        NCFileCollectorTabPill *const pill = [[NCFileCollectorTabPill alloc] initWithFrame:NSZeroRect];
        pill.collectionId = [NSString stringWithUTF8StdString:summary.id];
        pill.title = [NSString stringWithUTF8StdString:summary.title];
        pill.itemCount = summary.item_count;
        pill.missingCount = summary.missing_count;
        pill.active = (summary.id == m_ActiveId);
        pill.canClose = can_close;
        if( theme )
            [pill setThemeSnapshot:theme];

        pill.onSelect = ^(NSString *_cid) {
          if( FileCollectorOverlay *const me = weak_self )
              me->m_Storage->SetActiveCollection(_cid.UTF8String);
        };
        pill.onRename = ^(NSString *_cid, NSString *_new_title) {
          if( FileCollectorOverlay *const me = weak_self )
              me->m_Storage->RenameCollection(_cid.UTF8String, _new_title.UTF8String);
        };
        const std::string tab_id = summary.id;
        pill.shouldAcceptDrop = ^bool(id<NSDraggingInfo> _info) {
          FileCollectorOverlay *const me = weak_self;
          if( me == nil )
              return false;
          if( _info.draggingSource != nil && _info.draggingSource == me->m_ActiveDragSource ) {
              return me->m_ActiveDragCollectionId != tab_id;
          }
          return true;
        };
        pill.onDropPaths = ^(NSString *_cid, id<NSDraggingInfo> _info) {
          if( FileCollectorOverlay *const me = weak_self )
              [me handleDrop:_info intoCollectionId:_cid.UTF8String];
        };
        pill.onContextAction = ^(NSString *_cid, NSString *_action) {
          if( FileCollectorOverlay *const me = weak_self )
              [me handleTabAction:_action forCollectionId:_cid.UTF8String];
        };

        [m_TabStackView addArrangedSubview:pill];
    }

    const bool has_pending_rename = !m_PendingRenameCollectionId.empty();
    [self updateTabBarOverflowLayoutPreservingOffset:prev_scroll_x
                                scrollActiveIntoView:(active_changed || has_pending_rename)];

    if( has_pending_rename ) {
        const std::string pending_id = m_PendingRenameCollectionId;
        NCFileCollectorTabPill *target_pill = nil;
        for( NSView *v in m_TabStackView.arrangedSubviews ) {
            if( NCFileCollectorTabPill *const pill = nc::objc_cast<NCFileCollectorTabPill>(v) ) {
                if( pill.collectionId != nil && pending_id == pill.collectionId.UTF8String ) {
                    target_pill = pill;
                    break;
                }
            }
        }
        if( target_pill != nil ) {
            m_PendingRenameCollectionId.clear();
            const NSRect target_rect = [m_TabDocumentView convertRect:target_pill.bounds fromView:target_pill];
            [m_TabScrollView scrollRectToVisibleHorizontally:target_rect padding:kTabScrollPadding];
            [target_pill beginRename];
        }
    }
}

- (void)updateMatchesDisplay
{
    if( m_QuickFilterQuery.length == 0 ) {
        m_QuickFilterMatchesField.stringValue = @"";
        return;
    }
    const size_t count = m_QuickSearchSoftFiltering ? m_SoftMatchIndices.size() : m_VisibleIndices.size();
    m_QuickFilterMatchesField.intValue = static_cast<int>(count);
}

- (void)selectSoftMatchAtCursor
{
    if( m_SoftMatchIndices.empty() )
        return;
    m_SoftMatchCursor = std::clamp(m_SoftMatchCursor, 0, static_cast<int>(m_SoftMatchIndices.size()) - 1);
    const size_t row = m_SoftMatchIndices[static_cast<size_t>(m_SoftMatchCursor)];
    if( row < m_VisibleIndices.size() ) {
        [m_TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:false];
        [m_TableView scrollRowToVisible:static_cast<NSInteger>(row)];
    }
}

- (void)rebuildVisibleIndices
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab ) {
        m_FilterGen->fetch_add(1, std::memory_order_acq_rel);
        m_VisibleIndices.clear();
        m_SoftMatchIndices.clear();
        [self updateMatchesDisplay];
        return;
    }

    const auto filter = m_CompiledFilter;
    if( !filter || m_QuickFilterQuery.length == 0 ) {
        m_FilterGen->fetch_add(1, std::memory_order_acq_rel);
        m_SoftMatchIndices.clear();
        m_VisibleIndices.resize(tab->items.size());
        std::ranges::iota(m_VisibleIndices, size_t{0});
        [self updateMatchesDisplay];
        return;
    }

    const bool soft = m_QuickSearchSoftFiltering;
    if( soft ) {
        m_VisibleIndices.resize(tab->items.size());
        std::ranges::iota(m_VisibleIndices, size_t{0});
    }

    if( tab->items.size() <= kLargeCollectionThreshold ) {
        m_FilterGen->fetch_add(1, std::memory_order_acq_rel);
        std::vector<size_t> matched;
        matched.reserve(tab->items.size());
        ankerl::unordered_dense::map<std::string_view, bool, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>
            dir_cache;
        @autoreleasepool {
            for( size_t i = 0; i < tab->items.size(); ++i ) {
                if( MatchesFilter(tab->items[i], *filter, &dir_cache) )
                    matched.push_back(i);
            }
        }
        if( soft ) {
            m_SoftMatchIndices = std::move(matched);
            [self selectSoftMatchAtCursor];
        }
        else {
            m_SoftMatchIndices.clear();
            m_VisibleIndices = std::move(matched);
        }
        [self updateMatchesDisplay];
        return;
    }

    // Clamp stale indices immediately if the collection shrank, then filter >2k items off main thread.
    if( !soft )
        std::erase_if(m_VisibleIndices, [sz = tab->items.size()](size_t _idx) { return _idx >= sz; });
    const uint64_t gen = m_FilterGen->fetch_add(1, std::memory_order_acq_rel) + 1;
    const auto tab_snapshot = m_ActiveTab;
    const auto filter_gen = m_FilterGen;
    __weak FileCollectorOverlay *const weak_self = self;

    dispatch_to_background([weak_self, filter_gen, gen, tab_snapshot, filter, soft]() mutable {
        std::vector<size_t> matched;
        matched.reserve(std::min<size_t>(tab_snapshot->items.size(), 1024));
        ankerl::unordered_dense::map<std::string_view, bool, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>
            dir_cache;
        constexpr size_t kAutoreleaseBatchSize = 1024;
        const size_t total = tab_snapshot->items.size();
        for( size_t base = 0; base < total; base += kAutoreleaseBatchSize ) {
            if( filter_gen->load(std::memory_order_acquire) != gen )
                return;
            const size_t end = std::min(base + kAutoreleaseBatchSize, total);
            @autoreleasepool {
                for( size_t i = base; i < end; ++i ) {
                    if( (i & 255u) == 0 && filter_gen->load(std::memory_order_acquire) != gen )
                        return;
                    if( MatchesFilter(tab_snapshot->items[i], *filter, &dir_cache) )
                        matched.push_back(i);
                }
            }
        }
        if( filter_gen->load(std::memory_order_acquire) != gen )
            return;
        dispatch_to_main_queue([weak_self, filter_gen, gen, soft, matched = std::move(matched)]() mutable {
            FileCollectorOverlay *const me = weak_self;
            if( me == nil || filter_gen->load(std::memory_order_acquire) != gen )
                return;
            if( soft ) {
                me->m_SoftMatchIndices = std::move(matched);
            }
            else {
                me->m_VisibleIndices = std::move(matched);
            }
            [me updateMatchesDisplay];
            [me updateSummaryAndEmptyState];
            [me->m_TableView reloadData];
            if( soft ) {
                [me selectSoftMatchAtCursor];
            }
            else if( !me->m_VisibleIndices.empty() && me->m_TableView.selectedRowIndexes.count == 0 ) {
                [me->m_TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
            }
            [me updateOwnedPreviewIfVisible];
        });
    });
}

- (void)updateSummaryAndEmptyState
{
    const CollectionTab *const tab = [self currentTab];
    const size_t total = tab ? tab->items.size() : 0;
    const size_t missing = tab ? tab->MissingCount() : 0;
    const size_t valid = total - missing;

    if( missing > 0 ) {
        m_CleanMissingButton.hidden = false;
        m_CleanMissingButton.title = [NSString stringWithFormat:Loc(@"Clean Missing (%zu)"), missing];
        m_StatusSummaryLabel.stringValue = [NSString stringWithFormat:Loc(@"%zu items (%zu missing)"), total, missing];
    }
    else {
        m_CleanMissingButton.hidden = true;
        m_StatusSummaryLabel.stringValue =
            total == 1 ? Loc(@"1 item") : [NSString stringWithFormat:Loc(@"%zu items"), total];
    }

    // Only display the compact drag hint when the footer has comfortable breathing room (no ugly ellipsis).
    m_HintLabel.hidden = (missing > 0) || (self.bounds.size.width > 0 && self.bounds.size.width < 430.0);
    m_HintLabel.toolTip = Loc(@"Drag: Copy · ⌘ Move");

    m_CopyButton.enabled = (valid > 0);
    m_MoveButton.enabled = (valid > 0);
    m_ClearButton.enabled = (total > 0);

    if( total == 0 ) {
        [m_EmptyView configureWithIcon:@"tray.and.arrow.down"
                                 title:Loc(@"Drop files here to collect")
                              subtitle:Loc(@"Only source paths are bookmarked — no files are copied or deleted until "
                                           @"you drag them out.")];
        m_EmptyView.hidden = false;
    }
    else if( !m_QuickSearchSoftFiltering && m_VisibleIndices.empty() ) {
        [m_EmptyView configureWithIcon:@"magnifyingglass"
                                 title:Loc(@"No matching items")
                              subtitle:Loc(@"Try a different name, folder, or Pinyin initials filter.")];
        m_EmptyView.hidden = false;
    }
    else {
        m_EmptyView.hidden = true;
    }
}

- (void)updatePersistenceBannerAppearance
{
    const auto theme = m_ThemesManager ? m_ThemesManager->SelectedTheme() : nullptr;
    const bool is_dark = theme ? ThemeIsDark(*theme) : false;
    const bool blocked = m_Storage && m_Storage->PersistenceIsBlocked();
    NSColor *const tint = blocked ? NSColor.systemOrangeColor : NSColor.systemRedColor;
    void (^const apply)(void) = ^{
      self->m_PersistenceBanner.layer.backgroundColor = [tint colorWithAlphaComponent:is_dark ? 0.16 : 0.10].CGColor;
      self->m_PersistenceBannerIcon.contentTintColor = tint;
      self->m_PersistenceBannerLabel.textColor = NSColor.labelColor;
      self->m_PersistenceBannerSeparator.lineColor = [tint colorWithAlphaComponent:is_dark ? 0.30 : 0.25];
    };
    if( theme )
        [theme->Appearance() performAsCurrentDrawingAppearance:apply];
    else
        apply();
}

- (void)updatePersistenceBanner
{
    if( !m_Storage ) {
        m_PersistenceBanner.hidden = true;
        m_PersistenceBannerHeightConstraint.constant = 0.0;
        m_PersistenceBannerLabel.stringValue = @"";
        m_PersistenceBannerLabel.toolTip = nil;
        return;
    }

    const bool blocked = m_Storage->PersistenceIsBlocked();
    const bool write_failed = m_Storage->HasPersistenceFailure();
    if( !blocked && !write_failed ) {
        m_PersistenceBanner.hidden = true;
        m_PersistenceBannerHeightConstraint.constant = 0.0;
        m_PersistenceBannerLabel.stringValue = @"";
        m_PersistenceBannerLabel.toolTip = nil;
        return;
    }

    NSString *const msg =
        blocked ? Loc(@"Saved collections file is unreadable; changes are temporary and won't overwrite it.")
                : Loc(@"Collection changes could not be saved to disk.");
    m_PersistenceBannerLabel.stringValue = msg;
    m_PersistenceBannerLabel.toolTip = msg;
    m_PersistenceBanner.hidden = false;
    m_PersistenceBannerHeightConstraint.constant = 26.0;
    [self updatePersistenceBannerAppearance];
}

- (void)showNotice:(NSString *)_message
{
    [m_NoticeTimer invalidate];
    m_NoticeLabel.stringValue = _message ?: @"";
    m_NoticeBar.hidden = false;
    m_NoticeBar.alphaValue = 1.0;

    __weak FileCollectorOverlay *weak_self = self;
    m_NoticeTimer = [NSTimer scheduledTimerWithTimeInterval:3.2
                                                    repeats:false
                                                      block:^(NSTimer *) {
                                                        FileCollectorOverlay *const me = weak_self;
                                                        if( me == nil )
                                                            return;
                                                        [NSAnimationContext
                                                            runAnimationGroup:^(NSAnimationContext *ctx) {
                                                              ctx.duration = 0.25;
                                                              me->m_NoticeBar.animator.alphaValue = 0.0;
                                                            }
                                                            completionHandler:^{
                                                              if( me->m_NoticeBar.alphaValue < 0.05 )
                                                                  me->m_NoticeBar.hidden = true;
                                                            }];
                                                      }];
}

- (void)flashPaths:(const std::vector<std::string> &)_paths
{
    if( _paths.empty() )
        return;
    ++m_FlashGen;
    const uint64_t gen = m_FlashGen;
    for( const auto &p : _paths )
        m_FlashPaths[p] = gen;
    [m_TableView reloadData];

    [m_FlashTimer invalidate];
    __weak FileCollectorOverlay *weak_self = self;
    m_FlashTimer = [NSTimer scheduledTimerWithTimeInterval:0.85
                                                   repeats:false
                                                     block:^(NSTimer *) {
                                                       FileCollectorOverlay *const me = weak_self;
                                                       if( me == nil || me->m_FlashGen != gen )
                                                           return;
                                                       me->m_FlashPaths.clear();
                                                       [me->m_TableView reloadData];
                                                     }];
}

- (void)layout
{
    [super layout];
    [self updateTabBarOverflowLayoutPreservingOffset:std::nullopt scrollActiveIntoView:false];
    const CollectionTab *const tab = [self currentTab];
    const size_t missing = tab ? tab->MissingCount() : 0;
    const bool should_hide = (missing > 0) || (self.bounds.size.width > 0 && self.bounds.size.width < 430.0);
    if( m_HintLabel.hidden != should_hide )
        m_HintLabel.hidden = should_hide;
}

// ============================================================================
// Item Addition & Target Resolution
// ============================================================================

- (void)addNativeItems:(const std::vector<CollectedItemInput> &)_items
        nonNativeCount:(size_t)_non_native
      intoCollectionId:(const std::string &)_collection_id
{
    if( !_items.empty() ) {
        const auto res = m_Storage->AddItems(_collection_id, _items);
        if( _collection_id == m_ActiveId && !res.duplicate_indices.empty() && res.added_count == 0 &&
            res.duplicate_indices.size() <= 32 ) {
            if( const auto tab = m_Storage->CollectionSnapshotById(_collection_id) ) {
                std::vector<std::string> dup_paths;
                dup_paths.reserve(res.duplicate_indices.size());
                for( const size_t idx : res.duplicate_indices ) {
                    if( idx < tab->items.size() )
                        dup_paths.push_back(tab->items[idx].path);
                }
                [self flashPaths:dup_paths];
            }
        }
        if( _non_native > 0 ) {
            [self showNotice:[NSString stringWithFormat:Loc(@"Added %zu item(s); skipped %zu non-local item(s)."),
                                                        res.added_count,
                                                        _non_native]];
        }
        else if( res.added_count == 0 && res.duplicate_count > 0 ) {
            [self showNotice:Loc(@"Already in this collection")];
        }
    }
    else if( _non_native > 0 ) {
        [self showNotice:Loc(@"Only local or mounted files can be added to the File Collector.")];
    }
}

- (void)addListingItems:(const std::vector<VFSListingItem> &)_items
{
    std::vector<CollectedItemInput> native_items;
    native_items.reserve(_items.size());
    size_t non_native = 0;
    for( const auto &item : _items ) {
        if( item.IsDotDot() )
            continue;
        if( item.Host()->IsNativeFS() ) {
            native_items.push_back(CollectedItemInput{
                .path = item.Path(),
                .is_dir = item.IsDir(),
                .size = (!item.IsDir() && item.HasSize()) ? item.Size() : 0,
                .status = CollectedItemStatus::Valid,
            });
        }
        else {
            ++non_native;
        }
    }
    [self addNativeItems:native_items nonNativeCount:non_native intoCollectionId:m_ActiveId];
}

- (void)handleDrop:(id<NSDraggingInfo>)_info intoCollectionId:(const std::string &)_collection_id
{
    size_t non_native = 0;
    const auto items = ExtractNativeItemsFromDraggingInfo(_info, &non_native);
    [self addNativeItems:items nonNativeCount:non_native intoCollectionId:_collection_id];
}

- (std::vector<size_t>)selectedOrAllModelIndices:(bool)_fallback_to_all
{
    std::vector<size_t> out;
    NSIndexSet *const sel = m_TableView.selectedRowIndexes;
    if( sel.count > 0 ) {
        for( NSUInteger row = sel.firstIndex; row != NSNotFound; row = [sel indexGreaterThanIndex:row] ) {
            if( row < m_VisibleIndices.size() )
                out.push_back(m_VisibleIndices[row]);
        }
    }
    else if( _fallback_to_all ) {
        out = m_VisibleIndices;
    }
    return out;
}

- (std::vector<VFSListingItem>)fetchValidListingItemsForIndices:(const std::vector<size_t> &)_model_indices
                                                      leadIndex:(std::optional<size_t>)_lead_index
                                                       leadItem:(VFSListingItem *)_out_lead
                                                   skippedCount:(size_t *)_out_skipped
{
    const CollectionTab *const tab = [self currentTab];
    std::vector<VFSListingItem> result;
    if( !tab )
        return result;

    if( _model_indices.size() > kFastListingBatchThreshold ) {
        return BuildUnifiedListingItemsFromTab(
            *tab, _model_indices, *m_NativeHost, _lead_index, _out_lead, _out_skipped);
    }

    size_t skipped = 0;
    result.reserve(_model_indices.size());
    for( const size_t idx : _model_indices ) {
        if( idx >= tab->items.size() )
            continue;
        const auto &item = tab->items[idx];
        if( item.status == CollectedItemStatus::Missing || item.status == CollectedItemStatus::Unmounted ) {
            ++skipped;
            continue;
        }
        if( const auto listing = m_NativeHost->FetchSingleItemListing(item.path, 0) ) {
            const auto vfs_item = (*listing)->Item(0);
            if( _out_lead && _lead_index && *_lead_index == idx )
                *_out_lead = vfs_item;
            result.push_back(vfs_item);
        }
        else {
            ++skipped;
        }
    }
    if( _out_skipped )
        *_out_skipped = skipped;
    return result;
}

- (void)performTransferToOppositePanel:(bool)_is_copy
{
    PanelController *const target = m_OwnerPanel;
    if( target == nil || !target.isUniform || !target.vfs->IsWritable() ) {
        [self showNotice:Loc(@"Opposite panel is not writable.")];
        return;
    }

    const auto indices = [self selectedOrAllModelIndices:true];
    size_t skipped = 0;
    auto items = [self fetchValidListingItemsForIndices:indices
                                              leadIndex:std::nullopt
                                               leadItem:nullptr
                                           skippedCount:&skipped];
    if( items.empty() ) {
        [self showNotice:Loc(@"No valid items to transfer.")];
        return;
    }

    const auto opts = _is_copy ? MakeDefaultFileCopyOptions() : MakeDefaultFileMoveOptions();
    const auto op = std::make_shared<nc::ops::Copying>(items, target.currentDirectoryPath, target.vfs, opts);

    if( !_is_copy ) {
        const std::string col_id = m_ActiveId;
        __weak FileCollectorOverlay *weak_self = self;
        DragReceiver::AttachVerifiedMoveCallback(*op, items, [weak_self, col_id](std::vector<std::string> _moved) {
            if( FileCollectorOverlay *const me = weak_self ) {
                const size_t removed = me->m_Storage->RemovePaths(col_id, _moved);
                if( removed > 0 )
                    [me showNotice:[NSString
                                       stringWithFormat:Loc(@"Moved and removed %zu item(s) · ⌘Z to Undo"), removed]];
            }
        });
    }

    __weak PanelController *weak_target = target;
    op->ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [weak_target] {
        dispatch_to_main_queue([weak_target] {
            if( PanelController *const pc = weak_target )
                [pc hintAboutFilesystemChange];
        });
    });

    [target.mainWindowController enqueueOperation:op];
    if( skipped > 0 )
        [self showNotice:[NSString stringWithFormat:Loc(@"Skipped %zu missing item(s)."), skipped]];
}

// ============================================================================
// Drag-Out from Table
// ============================================================================

- (void)beginDragFromRow:(NSInteger)_row event:(NSEvent *)_event
{
    if( _row < 0 || static_cast<size_t>(_row) >= m_VisibleIndices.size() )
        return;

    const size_t clicked_model_idx = m_VisibleIndices[static_cast<size_t>(_row)];
    std::vector<size_t> drag_indices;
    if( [m_TableView isRowSelected:_row] ) {
        drag_indices = [self selectedOrAllModelIndices:false];
    }
    else {
        [m_TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:static_cast<NSUInteger>(_row)]
                 byExtendingSelection:false];
        drag_indices.push_back(clicked_model_idx);
    }

    size_t skipped = 0;
    VFSListingItem lead_item;
    auto vfs_items = [self fetchValidListingItemsForIndices:drag_indices
                                                  leadIndex:clicked_model_idx
                                                   leadItem:&lead_item
                                               skippedCount:&skipped];
    if( vfs_items.empty() ) {
        [self showNotice:Loc(@"Cannot drag missing items.")];
        return;
    }

    const std::string col_id = m_ActiveId;
    __weak FileCollectorOverlay *weak_self = self;
    NSCache<NSString *, NSImage *> *const cache = m_IconCache;
    auto icon_cb = [cache](const VFSListingItem &_item) -> NSImage * {
        CollectedItem dummy;
        dummy.path = _item.Path();
        dummy.filename = std::string{_item.Filename()};
        dummy.is_dir = _item.IsDir();
        dummy.status = CollectedItemStatus::Valid;
        return IconForCollectedItem(dummy, cache, false);
    };

    m_ActiveDragIndices = drag_indices;
    m_ActiveDragCollectionId = col_id;
    m_ActiveDragSource = DragSender::StartWithItems(
        m_TableView,
        _event,
        nil,
        std::move(vfs_items),
        lead_item,
        icon_cb,
        *m_NativeHost,
        true,
        [weak_self, col_id](std::vector<std::string> _moved) {
            if( FileCollectorOverlay *const me = weak_self ) {
                const size_t removed = me->m_Storage->RemovePaths(col_id, _moved);
                if( removed > 0 ) {
                    [me showNotice:[NSString
                                       stringWithFormat:Loc(@"Moved and removed %zu item(s) · ⌘Z to Undo"), removed]];
                }
            }
        });
    if( skipped > 0 && m_ActiveDragSource != nil )
        [self showNotice:[NSString stringWithFormat:Loc(@"Skipped %zu missing item(s)."), skipped]];
}

// ============================================================================
// Actions
// ============================================================================

- (void)onCreateCollection:(id) [[maybe_unused]] _sender
{
    const size_t next_num = m_TabSummaries.size() + 1;
    NSString *const title = [NSString stringWithFormat:Loc(@"Collection %zu"), next_num];
    m_PendingRenameCollectionId = m_Storage->CreateCollection(title.UTF8String);
}

- (void)onCloseOverlay:(id) [[maybe_unused]] _sender
{
    PanelController *const owner = m_OwnerPanel;
    if( owner != nil )
        [owner.state toggleFileCollectorInOppositePanel];
}

- (void)onCleanMissing:(id) [[maybe_unused]] _sender
{
    const size_t removed = m_Storage->RemoveMissingItems(m_ActiveId);
    if( removed > 0 ) {
        [self showNotice:[NSString stringWithFormat:Loc(@"Removed %zu missing item(s) · ⌘Z to Undo"), removed]];
        [self.window makeFirstResponder:m_TableView];
    }
}

- (void)onCopyToOpposite:(id) [[maybe_unused]] _sender
{
    [self performTransferToOppositePanel:true];
}

- (void)onMoveToOpposite:(id) [[maybe_unused]] _sender
{
    [self performTransferToOppositePanel:false];
}

- (void)onClearCollection:(id) [[maybe_unused]] _sender
{
    const size_t removed = m_Storage->ClearCollection(m_ActiveId);
    if( removed > 0 ) {
        [self showNotice:[NSString stringWithFormat:Loc(@"Cleared %zu item(s) · ⌘Z to Undo"), removed]];
        [self.window makeFirstResponder:m_TableView];
    }
}

- (void)handleTabAction:(NSString *)_action forCollectionId:(const std::string &)_cid
{
    if( [_action isEqualToString:@"copy_paths"] ) {
        const auto tab = m_Storage->CollectionSnapshotById(_cid);
        if( tab == nullptr || tab->items.empty() )
            return;
        std::string joined;
        size_t total_len = 0;
        for( const auto &item : tab->items )
            total_len += item.path.size() + 1;
        joined.reserve(total_len);
        for( size_t i = 0; i < tab->items.size(); ++i ) {
            if( i > 0 )
                joined.push_back('\n');
            joined.append(tab->items[i].path);
        }
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:[NSString stringWithUTF8StdString:joined]
                                          forType:NSPasteboardTypeString];
        [self showNotice:Loc(@"Copied file paths")];
    }
    else if( [_action isEqualToString:@"clean_missing"] ) {
        const size_t removed = m_Storage->RemoveMissingItems(_cid);
        if( removed > 0 ) {
            [self showNotice:[NSString stringWithFormat:Loc(@"Removed %zu missing item(s) · ⌘Z to Undo"), removed]];
            [self.window makeFirstResponder:m_TableView];
        }
    }
    else if( [_action isEqualToString:@"clear"] ) {
        const size_t removed = m_Storage->ClearCollection(_cid);
        if( removed > 0 ) {
            [self showNotice:[NSString stringWithFormat:Loc(@"Cleared %zu item(s) · ⌘Z to Undo"), removed]];
            [self.window makeFirstResponder:m_TableView];
        }
    }
    else if( [_action isEqualToString:@"delete"] ) {
        m_Storage->DeleteCollection(_cid);
    }
}

- (bool)isPreviewOwnedAndVisible
{
    return m_PreviewAdaptor != nil && m_PreviewAdaptor.isVisible && m_PreviewAdaptor.owner == self;
}

- (std::optional<CollectedItem>)focusedCollectedItem
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab )
        return std::nullopt;
    NSInteger row = m_TableView.selectedRow;
    if( row < 0 && m_TableView.selectedRowIndexes.count > 0 )
        row = static_cast<NSInteger>(m_TableView.selectedRowIndexes.firstIndex);
    if( row < 0 || static_cast<size_t>(row) >= m_VisibleIndices.size() )
        return std::nullopt;
    const size_t idx = m_VisibleIndices[static_cast<size_t>(row)];
    if( idx >= tab->items.size() )
        return std::nullopt;
    return tab->items[idx];
}

- (void)updateOwnedPreviewIfVisible
{
    if( ![self isPreviewOwnedAndVisible] )
        return;
    const auto focused = [self focusedCollectedItem];
    if( !focused ) {
        [m_PreviewAdaptor previewVFSItem:{} forPanel:nil];
        return;
    }
    if( focused->status == CollectedItemStatus::Missing ) {
        [m_PreviewAdaptor showStatusMessage:Loc(@"Item is missing from disk.")
                                      title:[NSString stringWithUTF8StdString:focused->filename]];
        return;
    }
    if( focused->status == CollectedItemStatus::Unmounted ) {
        [m_PreviewAdaptor showStatusMessage:Loc(@"Volume is unmounted.")
                                      title:[NSString stringWithUTF8StdString:focused->filename]];
        return;
    }
    const nc::vfs::VFSPath vfs_path{m_NativeHost->SharedPtr(), focused->path};
    [m_PreviewAdaptor previewVFSItem:vfs_path forPanel:nil];
}

- (void)toggleQuickLookPreview
{
    if( m_PreviewAdaptor == nil ) {
        NSBeep();
        return;
    }
    if( [self isPreviewOwnedAndVisible] ) {
        [m_PreviewAdaptor closeAndRestoreFocus];
        return;
    }
    const auto focused = [self focusedCollectedItem];
    if( !focused )
        return;
    if( focused->status == CollectedItemStatus::Missing || focused->status == CollectedItemStatus::Unmounted ) {
        [self showNotice:Loc(@"Selected item is missing or unmounted.")];
        NSBeep();
        return;
    }

    __weak FileCollectorOverlay *const weak_self = self;
    [m_PreviewAdaptor
          showForOwner:self
          parentWindow:self.window
        onRestoreFocus:^{
          if( FileCollectorOverlay *const me = weak_self; me != nil && me.window != nil && me.superview != nil ) {
              [me.window makeFirstResponder:me->m_TableView];
          }
        }];
    const nc::vfs::VFSPath vfs_path{m_NativeHost->SharedPtr(), focused->path};
    [m_PreviewAdaptor previewVFSItem:vfs_path forPanel:nil];
}

- (std::vector<size_t>)contextActionModelIndices
{
    const NSInteger clicked = m_TableView.clickedRow;
    if( clicked >= 0 && static_cast<size_t>(clicked) < m_VisibleIndices.size() &&
        ![m_TableView isRowSelected:clicked] ) {
        return {m_VisibleIndices[static_cast<size_t>(clicked)]};
    }
    return [self selectedOrAllModelIndices:false];
}

- (void)revealItemInOwnerPanel:(const CollectedItem &)_item
{
    PanelController *const owner = m_OwnerPanel;
    if( owner == nil )
        return;

    auto request = std::make_shared<DirectoryChangeRequest>();
    request->VFS = m_NativeHost->SharedPtr();
    if( _item.status == CollectedItemStatus::Missing ) {
        request->RequestedDirectory = _item.directory;
    }
    else {
        request->RequestedDirectory = _item.directory;
        request->RequestFocusedEntry = _item.filename;
    }
    request->PerformAsynchronous = true;
    [m_PreviewAdaptor closeIfOwnedBy:self];
    [owner GoToDirWithContext:request];
    [owner.state ActivatePanelByController:owner];
}

- (void)revealFocusedItemInOwnerPanel
{
    const NSInteger row = m_TableView.clickedRow >= 0 ? m_TableView.clickedRow : m_TableView.selectedRow;
    if( row < 0 || static_cast<size_t>(row) >= m_VisibleIndices.size() )
        return;
    if( const CollectionTab *const tab = [self currentTab] ) {
        const size_t idx = m_VisibleIndices[static_cast<size_t>(row)];
        if( idx < tab->items.size() )
            [self revealItemInOwnerPanel:tab->items[idx]];
    }
}

- (void)openDirectoryInOwnerPanel:(const CollectedItem &)_item
{
    PanelController *const owner = m_OwnerPanel;
    if( owner == nil )
        return;

    auto request = std::make_shared<DirectoryChangeRequest>();
    request->VFS = m_NativeHost->SharedPtr();
    request->RequestedDirectory = _item.path;
    request->PerformAsynchronous = true;
    request->InitiatedByUser = true;
    [m_PreviewAdaptor closeIfOwnedBy:self];
    [owner GoToDirWithContext:request];
    [owner.state ActivatePanelByController:owner];
}

- (void)openArchiveInOwnerPanel:(const CollectedItem &)_item
{
    PanelController *const owner = m_OwnerPanel;
    if( owner == nil )
        return;

    const uint64_t expected_epoch = [owner navigationEpoch];
    const std::string path = _item.path;
    const std::string filename = _item.filename;
    const VFSHostPtr host = m_NativeHost->SharedPtr();
    __weak PanelController *const weak_owner = owner;
    __weak FileCollectorOverlay *const weak_self = self;
    auto task = [path, filename, host, weak_owner, weak_self, expected_epoch](const std::function<bool()> &_cancelled) {
        if( _cancelled && _cancelled() )
            return;

        bool pwd_cancelled = false;
        const auto pwd_ask = [filename, _cancelled, &pwd_cancelled] {
            if( _cancelled && _cancelled() )
                return std::string{};
            std::string p;
            if( RunAskForPasswordModalWindow(filename, p) )
                return p;
            pwd_cancelled = true;
            return std::string{};
        };

        const auto arhost = nc::vfs::VFSArchiveProxy::OpenFileAsArchive(path, host, pwd_ask, _cancelled);
        if( _cancelled && _cancelled() )
            return;

        if( arhost ) {
            const auto request = std::make_shared<DirectoryChangeRequest>();
            request->RequestedDirectory = "/";
            request->VFS = arhost;
            request->PerformAsynchronous = true;
            request->InitiatedByUser = true;
            dispatch_to_main_queue([request, weak_owner, weak_self, expected_epoch] {
                PanelController *const strong_owner = weak_owner;
                if( strong_owner == nil || [strong_owner navigationEpoch] != expected_epoch )
                    return;
                if( FileCollectorOverlay *const me = weak_self )
                    [me->m_PreviewAdaptor closeIfOwnedBy:me];
                [strong_owner GoToDirWithContext:request];
                [strong_owner.state ActivatePanelByController:strong_owner];
            });
        }
        else if( !pwd_cancelled ) {
            dispatch_to_main_queue([weak_self] {
                if( FileCollectorOverlay *const me = weak_self ) {
                    [me showNotice:Loc(@"Could not open archive.")];
                    NSBeep();
                }
            });
        }
    };

    [owner commitCancelableLoadingTask:std::move(task)];
}

- (void)openURLsWithWorkspace:(NSArray<NSURL *> *)_urls
{
    if( _urls.count == 0 )
        return;
    if( _urls.count > kOpenItemsConfirmThreshold ) {
        NCAlert *const alert = [[NCAlert alloc] init];
        alert.messageText = [NSString
            stringWithFormat:Loc(@"Are you sure you want to open %zu items?"), static_cast<size_t>(_urls.count)];
        alert.informativeText = Loc(@"Opening many items at once may slow down your Mac.");
        [alert addButtonWithTitle:Loc(@"Open")];
        [alert addButtonWithTitle:Loc(@"Cancel")];
        if( [alert runModal] != NSAlertFirstButtonReturn )
            return;
    }
    NSWorkspaceOpenConfiguration *const config = [NSWorkspaceOpenConfiguration configuration];
    for( NSURL *const url in _urls ) {
        [NSWorkspace.sharedWorkspace openURL:url
                               configuration:config
                           completionHandler:^(NSRunningApplication *_app, NSError *_error) {
                             if( _app == nil && _error != nil )
                                 dispatch_to_main_queue([] { NSBeep(); });
                           }];
    }
}

- (void)openModelIndices:(const std::vector<size_t> &)_indices
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab || _indices.empty() )
        return;

    std::vector<const CollectedItem *> valid_items;
    valid_items.reserve(_indices.size());
    size_t skipped = 0;
    for( const size_t idx : _indices ) {
        if( idx >= tab->items.size() )
            continue;
        const auto &item = tab->items[idx];
        if( item.status == CollectedItemStatus::Missing || item.status == CollectedItemStatus::Unmounted ) {
            ++skipped;
            continue;
        }
        valid_items.push_back(&item);
    }

    if( valid_items.empty() ) {
        if( skipped > 0 ) {
            [self showNotice:Loc(@"Selected item is missing or unmounted.")];
            NSBeep();
        }
        return;
    }

    std::optional<bool> single_live_is_dir;
    if( valid_items.size() == 1 ) {
        const CollectedItem &item = *valid_items.front();
        struct stat st{};
        if( ::stat(item.path.c_str(), &st) != 0 ) {
            [self showNotice:Loc(@"Selected item is missing or unmounted.")];
            NSBeep();
            return;
        }
        const bool live_is_dir = S_ISDIR(st.st_mode);
        single_live_is_dir = live_is_dir;
        if( m_OwnerPanel != nil ) {
            if( live_is_dir ) {
                NSString *const ns_path = [NSString stringWithUTF8StdString:item.path];
                const bool is_package = ns_path != nil && [NSWorkspace.sharedWorkspace isFilePackageAtPath:ns_path];
                if( !is_package ) {
                    [self openDirectoryInOwnerPanel:item];
                    return;
                }
            }
            else if( IsArchiveFilename(item.filename, m_Config) ) {
                [self openArchiveInOwnerPanel:item];
                return;
            }
        }
    }

    NSMutableArray<NSURL *> *const urls = [NSMutableArray arrayWithCapacity:valid_items.size()];
    for( const CollectedItem *const item : valid_items ) {
        const bool is_dir =
            (valid_items.size() == 1 && single_live_is_dir.has_value()) ? *single_live_is_dir : item->is_dir;
        NSURL *const url = [NSURL fileURLWithFileSystemRepresentation:item->path.c_str()
                                                          isDirectory:is_dir
                                                        relativeToURL:nil];
        if( url != nil )
            [urls addObject:url];
    }
    [self openURLsWithWorkspace:urls];
    if( skipped > 0 )
        [self showNotice:[NSString stringWithFormat:Loc(@"Skipped %zu missing item(s)."), skipped]];
}

- (void)onRowDoubleClick:(id)_sender
{
    const NSInteger row = (_sender == m_TableView)
                              ? m_TableView.clickedRow
                              : (m_TableView.clickedRow >= 0 ? m_TableView.clickedRow : m_TableView.selectedRow);
    if( row < 0 || static_cast<size_t>(row) >= m_VisibleIndices.size() )
        return;
    [self openModelIndices:{m_VisibleIndices[static_cast<size_t>(row)]}];
}

- (void)onContextReveal:(id) [[maybe_unused]] _sender
{
    [self revealFocusedItemInOwnerPanel];
}

- (void)onContextOpen:(id) [[maybe_unused]] _sender
{
    [self openModelIndices:[self contextActionModelIndices]];
}

- (std::optional<std::string>)openableTerminalFolderPathForContext
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab )
        return std::nullopt;
    const auto indices = [self contextActionModelIndices];
    if( indices.size() != 1 )
        return std::nullopt;
    const size_t idx = indices.front();
    if( idx >= tab->items.size() )
        return std::nullopt;
    const auto &item = tab->items[idx];
    if( item.status == CollectedItemStatus::Missing || item.status == CollectedItemStatus::Unmounted )
        return std::nullopt;
    if( !nc::core::IsOpenableTerminalFolderPath(item.path) )
        return std::nullopt;
    return item.path;
}

- (void)onContextOpenInTerminal:(id) [[maybe_unused]] _sender
{
    if( const auto folder = [self openableTerminalFolderPathForContext]; folder && m_Config != nullptr )
        nc::core::OpenDirectoryInExternalTerminal(*folder, *m_Config, self.window);
}

- (void)onContextCopyPaths:(id) [[maybe_unused]] _sender
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab )
        return;
    const auto indices = [self contextActionModelIndices];
    if( indices.empty() )
        return;
    std::string joined;
    size_t total_len = 0;
    for( const size_t idx : indices ) {
        if( idx < tab->items.size() )
            total_len += tab->items[idx].path.size() + 1;
    }
    if( total_len == 0 )
        return;
    joined.reserve(total_len);
    bool first = true;
    for( const size_t idx : indices ) {
        if( idx >= tab->items.size() )
            continue;
        if( !first )
            joined.push_back('\n');
        first = false;
        joined.append(tab->items[idx].path);
    }
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:[NSString stringWithUTF8StdString:joined] forType:NSPasteboardTypeString];
    [self showNotice:Loc(@"Copied file paths")];
}

- (void)onContextRemove:(id) [[maybe_unused]] _sender
{
    const auto indices = [self contextActionModelIndices];
    if( indices.empty() )
        return;
    const size_t removed = m_Storage->RemoveIndices(m_ActiveId, indices);
    if( removed > 0 ) {
        [self showNotice:[NSString stringWithFormat:Loc(@"Removed %zu item(s) · ⌘Z to Undo"), removed]];
        [self.window makeFirstResponder:m_TableView];
    }
}

- (bool)hasValidContextActionItems
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab )
        return false;
    for( const size_t idx : [self contextActionModelIndices] ) {
        if( idx >= tab->items.size() )
            continue;
        const auto status = tab->items[idx].status;
        if( status != CollectedItemStatus::Missing && status != CollectedItemStatus::Unmounted )
            return true;
    }
    return false;
}

- (bool)canCopySelectedItems
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab )
        return false;
    for( const size_t idx : [self selectedOrAllModelIndices:false] ) {
        if( idx >= tab->items.size() )
            continue;
        const auto status = tab->items[idx].status;
        if( status != CollectedItemStatus::Missing && status != CollectedItemStatus::Unmounted )
            return true;
    }
    return false;
}

- (void)copySelectedURLsToPasteboard
{
    const auto indices = [self selectedOrAllModelIndices:false];
    if( indices.empty() )
        return;
    auto items = [self fetchValidListingItemsForIndices:indices
                                              leadIndex:std::nullopt
                                               leadItem:nullptr
                                           skippedCount:nullptr];
    if( !items.empty() ) {
        PasteboardSupport::WriteURLSPBoard(items, NSPasteboard.generalPasteboard);
        [self showNotice:[NSString stringWithFormat:Loc(@"Copied %zu file(s)"), items.size()]];
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)_item
{
    if( _item.action == @selector(undo:) )
        return m_Storage && m_Storage->CanUndo();
    if( _item.action == @selector(redo:) )
        return m_Storage && m_Storage->CanRedo();
    if( _item.action == @selector(copy:) )
        return [self canCopySelectedItems];
    if( _item.action == @selector(onContextOpen:) )
        return [self hasValidContextActionItems];
    if( _item.action == @selector(onContextReveal:) )
        return m_TableView.clickedRow >= 0 || m_TableView.selectedRow >= 0;
    if( _item.action == @selector(onContextOpenInTerminal:) ) {
        const auto folder = [self openableTerminalFolderPathForContext];
        const bool can_open = folder.has_value() && m_Config != nullptr;
        _item.hidden = !can_open;
        if( can_open )
            _item.title = nc::core::OpenInExternalTerminalMenuTitle(*m_Config);
        return can_open;
    }
    if( _item.action == @selector(onContextCopyPaths:) || _item.action == @selector(onContextRemove:) )
        return ![self contextActionModelIndices].empty();
    if( _item.action == @selector(onMainMenuPerformFindAction:) )
        return YES;
    return YES;
}

- (IBAction)copy:(id) [[maybe_unused]] _sender
{
    [self copySelectedURLsToPasteboard];
}

- (IBAction)onMainMenuPerformFindAction:(id) [[maybe_unused]] _sender
{
    [self activateQuickFilterInput];
}

- (IBAction)undo:(id) [[maybe_unused]] _sender
{
    if( m_Storage && m_Storage->Undo() )
        [self showNotice:Loc(@"Undone")];
}

- (IBAction)redo:(id) [[maybe_unused]] _sender
{
    if( m_Storage && m_Storage->Redo() )
        [self showNotice:Loc(@"Redone")];
}

- (BOOL)performKeyEquivalent:(NSEvent *)_event
{
    if( _event.type == NSEventTypeKeyDown ) {
        NSResponder *const fr = self.window.firstResponder;
        const bool focus_in_overlay =
            fr == m_TableView || (nc::objc_cast<NSView>(fr) != nil && [static_cast<NSView *>(fr) isDescendantOf:self]);
        if( focus_in_overlay ) {
            const nc::utility::ActionShortcut event_sc{nc::utility::ActionShortcut::EventData{_event}};
            if( MatchesActionShortcut(event_sc, "menu.file.find", "⌘f", m_Config) ) {
                [self activateQuickFilterInput];
                return YES;
            }
            if( fr == m_TableView ) {
                if( (_event.modifierFlags & NSEventModifierFlagCommand) != 0 &&
                    MatchesActionShortcut(event_sc, "panel.show_preview", " ", m_Config) ) {
                    [self toggleQuickLookPreview];
                    return YES;
                }
                const auto norm_event_sc = NormalizeBackspaceShortcut(event_sc);
                const bool is_cmd_backspace =
                    norm_event_sc.modifiers == nc::utility::NSEventModifierFlagsHolder{NSEventModifierFlagCommand} &&
                    (norm_event_sc.unicode == 0x007F || _event.keyCode == 51);
                if( is_cmd_backspace ||
                    MatchesActionShortcut(event_sc, "menu.command.move_to_trash", "⌘\u007f", m_Config) ) {
                    [self onContextRemove:nil];
                    return YES;
                }
            }
        }
    }
    return [super performKeyEquivalent:_event];
}

- (bool)handleTableKeyEvent:(NSEvent *)_event
{
    using namespace nc::panel::QuickSearch;
    const NSEventModifierFlags mods = _event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    if( mods & NSEventModifierFlagCommand )
        return false;
    const unsigned short key = _event.keyCode;
    NSString *const chars_raw = _event.charactersIgnoringModifiers ?: @"";

    // Esc clears active quick filter first, then dismisses an owned floating preview
    if( key == 53 ) {
        if( m_QuickFilterQuery.length > 0 || m_QuickFilterExplicitInput ) {
            [self clearQuickFilterRestoreFocus:true];
            return true;
        }
        if( [self isPreviewOwnedAndVisible] ) {
            [m_PreviewAdaptor closeAndRestoreFocus];
            return true;
        }
    }

    // Space (or custom panel.show_preview shortcut) toggles unified floating preview
    const nc::utility::ActionShortcut event_sc{nc::utility::ActionShortcut::EventData{_event}};
    if( MatchesActionShortcut(event_sc, "panel.show_preview", " ", m_Config) ) {
        [self toggleQuickLookPreview];
        return true;
    }

    // Return / Enter opens (executes) selected item(s); Shift+Return reveals in opposite panel
    if( key == 36 || key == 76 ) {
        if( mods & NSEventModifierFlagShift )
            [self revealFocusedItemInOwnerPanel];
        else
            [self openModelIndices:[self selectedOrAllModelIndices:false]];
        return true;
    }
    // F5 (Copy to opposite) / F6 (Move to opposite)
    if( key == 96 ) {
        [self performTransferToOppositePanel:true];
        return true;
    }
    if( key == 97 ) {
        [self performTransferToOppositePanel:false];
        return true;
    }
    // Forward Delete — ONLY removes from collector list, never touches disk!
    if( key == 117 ) {
        [self onContextRemove:nil];
        return true;
    }

    // Soft-filter match cycling (matches NCPanelQuickSearch)
    if( m_QuickSearchSoftFiltering && m_QuickFilterQuery.length > 0 &&
        IsQuickSearchModifier(_event.modifierFlags, m_QuickSearchModifier) ) {
        if( IsDown(chars_raw) ) {
            if( !m_SoftMatchIndices.empty() ) {
                m_SoftMatchCursor = std::min(m_SoftMatchCursor + 1, static_cast<int>(m_SoftMatchIndices.size()) - 1);
                [self selectSoftMatchAtCursor];
            }
            m_SoftFilterLastAction = nc::base::machtime();
            [self scheduleSoftFilterTimeout];
            return true;
        }
        if( IsUp(chars_raw) ) {
            if( !m_SoftMatchIndices.empty() ) {
                m_SoftMatchCursor = std::max(0, m_SoftMatchCursor - 1);
                [self selectSoftMatchAtCursor];
            }
            m_SoftFilterLastAction = nc::base::machtime();
            [self scheduleSoftFilterTimeout];
            return true;
        }
        if( IsLeft(chars_raw) ) {
            if( !m_SoftMatchIndices.empty() ) {
                m_SoftMatchCursor = 0;
                [self selectSoftMatchAtCursor];
            }
            m_SoftFilterLastAction = nc::base::machtime();
            [self scheduleSoftFilterTimeout];
            return true;
        }
        if( IsRight(chars_raw) ) {
            if( !m_SoftMatchIndices.empty() ) {
                m_SoftMatchCursor = static_cast<int>(m_SoftMatchIndices.size()) - 1;
                [self selectSoftMatchAtCursor];
            }
            m_SoftFilterLastAction = nc::base::machtime();
            [self scheduleSoftFilterTimeout];
            return true;
        }
    }

    // Backspace: edits active filter query, guards 250ms post-discard, otherwise removes selected items
    if( key == 51 || IsBackspace(chars_raw) ) {
        if( m_QuickFilterQuery.length > 0 ) {
            NSString *const next = ModifyStringByKeyDownString(m_QuickFilterQuery, @"\x7f");
            if( next == nil || next.length == 0 ) {
                m_LastDiscardByBackspace = nc::base::machtime();
                [self clearQuickFilterRestoreFocus:true];
            }
            else {
                [self applyQuickFilterQuery:next allowDebounce:true];
            }
            return true;
        }
        if( m_LastDiscardByBackspace + g_BackspaceAfterDiscardGuard >= nc::base::machtime() )
            return true;
        [self onContextRemove:nil];
        return true;
    }

    // Direct quick-search typing (reuses shared Panel QuickSearch rules)
    if( IsQuickSearchModifier(_event.modifierFlags, m_QuickSearchModifier) && chars_raw.length > 0 &&
        ![self isIgnoredQuickSearchChar:chars_raw] && IsQuickSearchStringCharacter(chars_raw) ) {
        NSString *base = m_QuickFilterQuery;
        if( m_QuickSearchSoftFiltering && m_SoftFilterLastAction + g_SoftFilteringTimeout < nc::base::machtime() ) {
            base = nil;
            m_SoftMatchCursor = 0;
        }
        NSString *const key_decomposed = chars_raw.decomposedStringWithCanonicalMapping;
        NSString *const next = ModifyStringByKeyDownString(base, key_decomposed);
        if( next.length > 0 ) {
            [self applyQuickFilterQuery:next allowDebounce:true];
            return true;
        }
    }

    return false;
}

// ============================================================================
// Quick Filter Application & NSTextFieldDelegate
// ============================================================================

- (void)runCompiledQuickFilterNow
{
    if( m_QuickFilterQuery.length == 0 ) {
        m_CompiledFilter.reset();
    }
    else {
        m_CompiledFilter =
            std::make_shared<CompiledCollectorFilter>(m_QuickFilterQuery, m_QuickSearchWhere, m_QuickSearchShowTyping);
    }
    [self rebuildVisibleIndices];
    [self updateSummaryAndEmptyState];
    [m_TableView reloadData];
    if( !m_QuickSearchSoftFiltering && m_QuickFilterQuery.length > 0 && !m_VisibleIndices.empty() &&
        m_TableView.selectedRowIndexes.count == 0 ) {
        [m_TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
    }
    else if( m_QuickSearchSoftFiltering && !m_SoftMatchIndices.empty() ) {
        [self selectSoftMatchAtCursor];
    }
    [self updateOwnedPreviewIfVisible];
}

- (void)applyQuickFilterQuery:(NSString *)_query allowDebounce:(bool)_allow_debounce
{
    [m_FilterTimer invalidate];
    m_FilterTimer = nil;

    m_QuickFilterQuery = _query.length > 0 ? [_query copy] : nil;
    if( m_QuickFilterField.stringValue != m_QuickFilterQuery &&
        ![m_QuickFilterField.stringValue isEqualToString:(m_QuickFilterQuery ?: @"")] ) {
        m_QuickFilterField.stringValue = m_QuickFilterQuery ?: @"";
    }
    [self updateQuickFilterBarVisibility];

    if( m_QuickSearchSoftFiltering && m_QuickFilterQuery.length > 0 ) {
        m_SoftFilterLastAction = nc::base::machtime();
        [self scheduleSoftFilterTimeout];
    }

    if( _allow_debounce && m_ActiveTab && m_ActiveTab->items.size() > kLargeCollectionThreshold ) {
        [self updateMatchesDisplay];
        __weak FileCollectorOverlay *weak_self = self;
        m_FilterTimer = [NSTimer scheduledTimerWithTimeInterval:kFilterDebounceSeconds
                                                        repeats:false
                                                          block:^(NSTimer *) {
                                                            if( FileCollectorOverlay *const me = weak_self ) {
                                                                me->m_FilterTimer = nil;
                                                                [me runCompiledQuickFilterNow];
                                                            }
                                                          }];
        return;
    }

    [self runCompiledQuickFilterNow];
}

- (void)controlTextDidChange:(NSNotification *)_obj
{
    if( _obj.object != m_QuickFilterField )
        return;
    NSString *const raw = m_QuickFilterField.stringValue ?: @"";
    if( raw.length == 0 ) {
        [self clearQuickFilterRestoreFocus:true];
        return;
    }
    [self applyQuickFilterQuery:raw allowDebounce:true];
}

- (void)controlTextDidEndEditing:(NSNotification *)_obj
{
    if( _obj.object != m_QuickFilterField )
        return;
    if( m_QuickFilterQuery.length == 0 && m_QuickFilterExplicitInput ) {
        m_QuickFilterExplicitInput = false;
        [self updateQuickFilterBarVisibility];
    }
}

- (BOOL)control:(NSControl *)_control
               textView:(NSTextView *) [[maybe_unused]] _text_view
    doCommandBySelector:(SEL)_command
{
    if( _control != m_QuickFilterField )
        return false;
    if( _command == @selector(cancelOperation:) ) {
        [self clearQuickFilterRestoreFocus:true];
        return true;
    }
    if( _command == @selector(insertNewline:) || _command == @selector(moveDown:) || _command == @selector(moveUp:) ) {
        if( m_QuickFilterQuery.length == 0 ) {
            m_QuickFilterExplicitInput = false;
            [self updateQuickFilterBarVisibility];
        }
        [self focusOverlay];
        return true;
    }
    return false;
}

// ============================================================================
// NSTableViewDataSource / NSTableViewDelegate
// ============================================================================

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _tv
{
    return static_cast<NSInteger>(m_VisibleIndices.size());
}

- (void)tableViewSelectionDidChange:(NSNotification *) [[maybe_unused]] _notification
{
    [self updateOwnedPreviewIfVisible];
}

- (NSTableRowView *)tableView:(NSTableView *) [[maybe_unused]] _tv rowViewForRow:(NSInteger)_row
{
    static NSString *const ident = @"NCFileCollectorRowView";
    NCFileCollectorRowView *rv = [m_TableView makeViewWithIdentifier:ident owner:self];
    if( rv == nil ) {
        rv = [[NCFileCollectorRowView alloc] initWithFrame:NSZeroRect];
        rv.identifier = ident;
    }
    [rv setThemeSnapshot:m_ThemesManager->SelectedTheme()];
    rv.oddRow = (_row % 2) == 1;
    rv.itemStatus = CollectedItemStatus::Unknown;
    rv.flashHighlighted = false;
    if( const CollectionTab *const tab = [self currentTab] ) {
        if( _row >= 0 && static_cast<size_t>(_row) < m_VisibleIndices.size() ) {
            const size_t model_idx = m_VisibleIndices[static_cast<size_t>(_row)];
            if( model_idx < tab->items.size() ) {
                rv.itemStatus = tab->items[model_idx].status;
                rv.flashHighlighted = m_FlashPaths.contains(tab->items[model_idx].path);
            }
        }
    }
    return rv;
}

- (NSView *)tableView:(NSTableView *) [[maybe_unused]] _tv
    viewForTableColumn:(NSTableColumn *) [[maybe_unused]] _col
                   row:(NSInteger)_row
{
    const CollectionTab *const tab = [self currentTab];
    if( !tab || _row < 0 || static_cast<size_t>(_row) >= m_VisibleIndices.size() )
        return nil;

    const size_t model_idx = m_VisibleIndices[static_cast<size_t>(_row)];
    if( model_idx >= tab->items.size() )
        return nil;

    static NSString *const ident = @"NCFileCollectorRowCell";
    NCFileCollectorRowCellView *cell = [m_TableView makeViewWithIdentifier:ident owner:self];
    if( cell == nil ) {
        cell = [[NCFileCollectorRowCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = ident;
    }

    const auto &item = tab->items[model_idx];
    NSImage *const icon = IconForCollectedItem(item, m_IconCache, true);
    nc::panel::data::QuickSearchHighlight qs_hl;
    if( m_QuickSearchShowTyping && m_CompiledFilter && m_QuickFilterQuery.length > 0 ) {
        std::ignore =
            m_CompiledFilter->fn_prepared.IsValidName(item.filename, HasFilenameExtension(item.filename), qs_hl);
    }
    [cell configureWithItem:item icon:icon qsHighlight:qs_hl];
    [m_TableView syncCell:cell forRow:_row];

    __weak FileCollectorOverlay *weak_self = self;
    cell.onRemoveClicked = ^(NSString *_path) {
      if( FileCollectorOverlay *const me = weak_self ) {
          const std::string p{_path.UTF8String};
          if( me->m_Storage->RemovePaths(me->m_ActiveId, std::span<const std::string>{&p, 1}) > 0 ) {
              [me showNotice:Loc(@"Removed 1 item · ⌘Z to Undo")];
              [me.window makeFirstResponder:me->m_TableView];
          }
      }
    };
    return cell;
}

- (NSDragOperation)tableView:(NSTableView *)_tv
                validateDrop:(id<NSDraggingInfo>)_info
                 proposedRow:(NSInteger)_row
       proposedDropOperation:(NSTableViewDropOperation)_op
{
    if( _info.draggingSource != nil && _info.draggingSource == m_ActiveDragSource ) {
        if( m_ActiveDragCollectionId != m_ActiveId ) {
            [_tv setDropRow:-1 dropOperation:NSTableViewDropOn];
            _info.numberOfValidItemsForDrop = 1;
            _info.draggingFormation = NSDraggingFormationNone;
            m_DropBorderView.active = true;
            return NSDragOperationCopy;
        }
        m_DropBorderView.active = false;
        if( m_QuickFilterQuery.length == 0 ) {
            if( _op == NSTableViewDropOn )
                [_tv setDropRow:_row dropOperation:NSTableViewDropAbove];
            _info.numberOfValidItemsForDrop = 1;
            _info.draggingFormation = NSDraggingFormationNone;
            return NSDragOperationMove;
        }
        return NSDragOperationNone;
    }

    const bool is_local_source = nc::objc_cast<FilesDraggingSource>(_info.draggingSource) != nil;
    if( is_local_source ||
        [_info.draggingPasteboard availableTypeFromArray:@[FilesDraggingSource.fileURLsDragUTI]] != nil ) {
        [_tv setDropRow:-1 dropOperation:NSTableViewDropOn];
        if( is_local_source ) {
            _info.numberOfValidItemsForDrop = 1;
            _info.draggingFormation = NSDraggingFormationNone;
        }
        m_DropBorderView.active = true;
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] _tv
       acceptDrop:(id<NSDraggingInfo>)_info
              row:(NSInteger)_row
    dropOperation:(NSTableViewDropOperation) [[maybe_unused]] _op
{
    m_DropBorderView.active = false;
    if( _info.draggingSource != nil && _info.draggingSource == m_ActiveDragSource ) {
        if( m_ActiveDragCollectionId != m_ActiveId ) {
            m_ActiveDragSource.handledLocally = true;
            [self handleDrop:_info intoCollectionId:m_ActiveId];
            return true;
        }
        if( m_QuickFilterQuery.length == 0 ) {
            m_ActiveDragSource.handledLocally = true;
            const size_t target = _row >= 0 ? static_cast<size_t>(_row) : m_VisibleIndices.size();
            return m_Storage->ReorderItems(m_ActiveId, m_ActiveDragIndices, target);
        }
        return false;
    }

    [self handleDrop:_info intoCollectionId:m_ActiveId];
    return true;
}

// ============================================================================
// Container NSDraggingDestination (covers empty state & margins)
// ============================================================================

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)_sender
{
    if( _sender.draggingSource != nil && _sender.draggingSource == m_ActiveDragSource &&
        m_ActiveDragCollectionId == m_ActiveId )
        return NSDragOperationNone;
    const bool is_local_source = nc::objc_cast<FilesDraggingSource>(_sender.draggingSource) != nil;
    if( is_local_source ||
        [_sender.draggingPasteboard availableTypeFromArray:@[FilesDraggingSource.fileURLsDragUTI]] != nil ) {
        if( is_local_source ) {
            _sender.numberOfValidItemsForDrop = 1;
            _sender.draggingFormation = NSDraggingFormationNone;
        }
        m_DropBorderView.active = true;
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)_sender
{
    return [self draggingEntered:_sender];
}

- (void)draggingExited:(id<NSDraggingInfo>) [[maybe_unused]] _sender
{
    m_DropBorderView.active = false;
}

- (void)draggingEnded:(id<NSDraggingInfo>) [[maybe_unused]] _sender
{
    m_DropBorderView.active = false;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)_sender
{
    m_DropBorderView.active = false;
    if( _sender.draggingSource != nil && _sender.draggingSource == m_ActiveDragSource )
        m_ActiveDragSource.handledLocally = true;
    [self handleDrop:_sender intoCollectionId:m_ActiveId];
    return true;
}

@end
