#import "NCPanelPathBarController.h"

#import "NCPanelPathBarView.h"
#include "NCPanelPathBarPresentation.h"
#include <Base/dispatch_cpp.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>

using namespace nc::panel;

static std::vector<PanelHeaderBreadcrumb> NCPlainPathBreadcrumbs(NSString *path)
{
    PanelHeaderBreadcrumb breadcrumb;
    breadcrumb.label = path ?: @"";
    breadcrumb.is_current_directory = true;
    return {breadcrumb};
}

static NSString *NCPathDisplayStringForSelection(NSString *display_path)
{
    if( display_path.length <= 1 )
        return display_path ?: @"";
    if( [display_path hasSuffix:@"/"] )
        return [display_path substringToIndex:display_path.length - 1];
    return display_path;
}

@interface NCPanelPathBarController ()
- (void)setPlainDisplayPath:(NSString *)displayPath;
- (void)setDisplayPath:(NSString *)displayPath directoryContext:(const PanelPathContext &)directoryContext;
- (void)refreshPathBarContent;
- (void)beginFullPathSelection;
- (void)endFullPathSelectionUI;
- (void)removeOutsideClickMonitorIfNeeded;
- (void)handleOutsideMouseDownWhileFullPathSelection:(NSEvent *)event;
- (nullable NSString *)posixPathForContextMenuAtPoint:(NSPoint)pointInBreadcrumbsCoords;
- (NSMenu *)contextMenuForPOSIXPath:(NSString *)path;
- (void)handleContextMenuItem:(NSMenuItem *)item;
- (void)activateOwningPanelIfNeeded;
@end

@implementation NCPanelPathBarController {
    NCPanelPathBarView *m_View;
    std::vector<PanelHeaderBreadcrumb> m_Breadcrumbs;
    NSString *m_PlainPath;
    NSString *m_FullPathForSelection;
    NSString *m_POSIXPathForActions;
    id m_OutsideClickMonitor;
    NSFont *m_Font;
    NSColor *m_TextColor;
    NSColor *m_SeparatorColor;
    NSColor *m_HoverFillColor;
    double m_HoverPadX;
    double m_HoverPadY;
    unsigned m_HoverCornerRadius;
    double m_SeparatorVerticalNudgeCoefficient;
    uint64_t m_EditSession;
    bool m_IsNativeFS;
}

@synthesize defaultResponder;
@synthesize directoryContextProvider = _directoryContextProvider;
@synthesize navigateToVFSPathCallback = _navigateToVFSPathCallback;
@synthesize contextMenuAction = _contextMenuAction;
@synthesize externalTerminalMenuTitleProvider = _externalTerminalMenuTitleProvider;
@synthesize editContextProvider = _editContextProvider;
@synthesize editNavigationHandler = _editNavigationHandler;
@synthesize fullPathSelectionActive = _fullPathSelectionActive;

- (bool)pathEditingActive
{
    return m_View.pathEditingActive;
}

- (instancetype)init
{
    self = [super init];
    if( self ) {
        m_View = [[NCPanelPathBarView alloc] initWithFrame:NSZeroRect];
        _fullPathSelectionActive = false;
        m_HoverPadX = 0;
        m_HoverPadY = 0;
        m_HoverCornerRadius = 0;
        m_SeparatorVerticalNudgeCoefficient = 0.;
        m_IsNativeFS = false;

        __weak NCPanelPathBarController *weak_self = self;
        m_View.onCancelFullPathSelection = ^{
          if( NCPanelPathBarController *const controller = weak_self )
              [controller cancelFullPathSelectionIfActive];
        };
        // Focus moved elsewhere (keyboard shortcut, another panel, the terminal...): leave the selection mode but
        // don't take the focus back.
        m_View.onFullPathTextResigned = ^{
          NCPanelPathBarController *const controller = weak_self;
          if( controller && controller.fullPathSelectionActive )
              [controller endFullPathSelectionUI];
        };
        m_View.onCommitPathEdit = ^(NSString *rawInput) {
          if( NCPanelPathBarController *const controller = weak_self )
              [controller commitPathEditInput:rawInput];
        };
        m_View.onCancelPathEdit = ^(bool restoreFocus) {
          if( NCPanelPathBarController *const controller = weak_self )
              [controller cancelPathEditingRestoreFocus:restoreFocus];
        };

        __weak NCPanelBreadcrumbsView *weak_breadcrumbs = m_View.breadcrumbsView;
        m_View.breadcrumbsView.menuForEventBlock = ^NSMenu *(NSEvent *event) {
          NCPanelPathBarController *const controller = weak_self;
          NCPanelBreadcrumbsView *const breadcrumbs = weak_breadcrumbs;
          if( controller == nil || breadcrumbs == nil || !controller.contextMenuAction )
              return nil;
          const NSPoint point = [breadcrumbs convertPoint:event.locationInWindow fromView:nil];
          NSString *const path = [controller posixPathForContextMenuAtPoint:point];
          if( path.length == 0 )
              return nil;
          return [controller contextMenuForPOSIXPath:path];
        };
    }
    return self;
}

- (NSView *)view
{
    return m_View;
}

- (void)dealloc
{
    [self removeOutsideClickMonitorIfNeeded];
}

- (void)applyTheme:(const HeaderTheme &)theme active:(bool)active
{
    m_Font = theme.Font();
    m_TextColor = active ? theme.ActiveTextColor() : theme.TextColor();
    m_SeparatorColor = theme.PathSeparatorColor();
    m_HoverFillColor = theme.PathAccentColor();
    m_HoverPadX = theme.PathHoverPadX();
    m_HoverPadY = theme.PathHoverPadY();
    m_HoverCornerRadius = theme.PathHoverCornerRadius();
    m_SeparatorVerticalNudgeCoefficient = theme.PathSeparatorVerticalNudgeCoefficient();

    if( self.pathEditingActive ) {
        [m_View applyEditThemeFont:m_Font textColor:m_TextColor];
    }
    else if( self.fullPathSelectionActive ) {
        m_View.pathTextView.font = m_Font;
        m_View.pathTextView.textColor = m_TextColor;
        [m_View syncPathTextViewVerticalAlignmentWithFont:m_Font];
    }
    else {
        [self refreshPathBarContent];
    }
}

- (void)setDisplayPath:(NSString *)displayPath
{
    if( self.directoryContextProvider ) {
        const auto directory_context = self.directoryContextProvider();
        if( directory_context.has_value() ) {
            [self setDisplayPath:displayPath directoryContext:*directory_context];
            return;
        }
    }
    [self setPlainDisplayPath:displayPath];
}

// Leaves full-path selection or inline editing because the displayed path is about to change.
- (void)leaveFullPathSelectionForNewPath
{
    if( self.pathEditingActive ) {
        ++m_EditSession;
        [self removeOutsideClickMonitorIfNeeded];
        NSResponder *const fr = m_View.window.firstResponder;
        const bool had_focus = (fr == m_View.editTextField || fr == m_View.editTextField.currentEditor);
        if( had_focus && self.defaultResponder != nil )
            [m_View.window makeFirstResponder:self.defaultResponder];
        [m_View exitPathEditing];
    }
    if( !self.fullPathSelectionActive )
        return;
    [self removeOutsideClickMonitorIfNeeded];
    _fullPathSelectionActive = false;
    // Hand the focus over before the text view is hidden: hiding it makes AppKit resign it on its own and move
    // the focus elsewhere.
    if( m_View.window != nil && m_View.window.firstResponder == m_View.pathTextView && self.defaultResponder != nil )
        [m_View.window makeFirstResponder:self.defaultResponder];
    [m_View exitFullPathSelection];
}

- (void)setPlainDisplayPath:(NSString *)displayPath
{
    [self leaveFullPathSelectionForNewPath];
    m_Breadcrumbs.clear();
    m_FullPathForSelection = nil;
    m_POSIXPathForActions = nil;
    m_PlainPath = [displayPath copy] ?: @"";
    m_IsNativeFS = false;
    [self refreshPathBarContent];
}

- (void)setDisplayPath:(NSString *)displayPath directoryContext:(const PanelPathContext &)directoryContext
{
    [self leaveFullPathSelectionForNewPath];
    const auto breadcrumbs = BuildPanelHeaderBreadcrumbs(directoryContext);
    if( breadcrumbs.empty() ) {
        [self setPlainDisplayPath:displayPath];
        return;
    }

    m_Breadcrumbs = breadcrumbs;
    m_FullPathForSelection = [NCPathDisplayStringForSelection(displayPath) copy];
    const auto posix_path = NormalizePanelHeaderPOSIXPathForActions(directoryContext.posix_path);
    m_POSIXPathForActions = [NSString stringWithUTF8StdString:posix_path];
    m_PlainPath = nil;
    m_IsNativeFS = directoryContext.is_native_fs;
    [self refreshPathBarContent];
}

- (void)installOutsideClickMonitor
{
    [self removeOutsideClickMonitorIfNeeded];
    __weak NCPanelPathBarController *weak_self = self;
    m_OutsideClickMonitor = [NSEvent
        addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown
                                     handler:^NSEvent *(NSEvent *event) {
                                       NCPanelPathBarController *const controller = weak_self;
                                       if( controller != nil &&
                                           (controller.fullPathSelectionActive || controller.pathEditingActive) ) {
                                           [controller handleOutsideMouseDownWhileFullPathSelection:event];
                                       }
                                       return event;
                                     }];
}

- (void)beginPathEditing
{
    if( m_Breadcrumbs.empty() || !self.editContextProvider || !self.editNavigationHandler )
        return;
    const auto ctx = self.editContextProvider();
    if( !ctx.has_value() )
        return;
    if( self.fullPathSelectionActive ) {
        _fullPathSelectionActive = false;
        [m_View exitFullPathSelection];
    }
    ++m_EditSession;
    m_View.breadcrumbsView.hoveredSegmentIndex = -1;
    NSString *initial = nil;
    if( !ctx->cwd.empty() ) {
        initial = NCPathDisplayStringForSelection([NSString stringWithUTF8StdString:ctx->cwd]);
    }
    else if( m_POSIXPathForActions.length > 0 ) {
        initial = m_POSIXPathForActions;
    }
    else {
        initial = m_FullPathForSelection ?: @"";
    }
    [m_View enterPathEditingWithString:initial
                                  font:(m_Font ?: [NSFont systemFontOfSize:13.])textColor
                                      :(m_TextColor ?: NSColor.textColor)];
    [self installOutsideClickMonitor];
}

- (bool)cancelPathEditingRestoreFocus:(bool)restoreFocus
{
    if( !self.pathEditingActive )
        return false;
    ++m_EditSession;
    [self removeOutsideClickMonitorIfNeeded];
    [m_View exitPathEditing];
    if( restoreFocus && m_View.window != nil && self.defaultResponder != nil )
        [m_View.window makeFirstResponder:self.defaultResponder];
    [self refreshPathBarContent];
    return true;
}

- (void)commitPathEditInput:(NSString *)rawInput
{
    if( !self.pathEditingActive || !self.editContextProvider || !self.editNavigationHandler )
        return;
    const auto ctx = self.editContextProvider();
    if( !ctx.has_value() ) {
        [self cancelPathEditingRestoreFocus:true];
        return;
    }

    const char *const utf8 = (rawInput ?: @"").UTF8String;
    const std::string_view raw_sv = utf8 != nullptr ? std::string_view{utf8} : std::string_view{};
    const auto resolved = ResolvePathBarEditInput(raw_sv, *ctx);
    if( !resolved.valid ) {
        if( resolved.error == PathBarEditError::Empty ) {
            [self cancelPathEditingRestoreFocus:true];
            return;
        }
        [m_View showPathEditError:NSLocalizedString(@"Invalid path", "Inline path bar error")];
        NSBeep();
        return;
    }

    const auto validated = ValidatePathBarTarget(resolved.resolved_path, ctx->is_native_fs);
    if( !validated.valid ) {
        NSString *const msg = (validated.error == PathBarEditError::NotDirectory)
                                  ? NSLocalizedString(@"Not a folder", "Inline path bar error")
                                  : (validated.error == PathBarEditError::InvalidPath
                                         ? NSLocalizedString(@"Invalid path", "Inline path bar error")
                                         : NSLocalizedString(@"Folder not found", "Inline path bar error"));
        [m_View showPathEditError:msg];
        NSBeep();
        return;
    }

    [m_View clearPathEditError];
    const uint64_t session = ++m_EditSession;
    __weak NCPanelPathBarController *weak_self = self;
    self.editNavigationHandler(
        validated.resolved_path, [weak_self, session](const std::expected<void, nc::Error> &_res) {
            dispatch_to_main_queue([weak_self, session, _res] {
                NCPanelPathBarController *const me = weak_self;
                if( me == nil || me->m_EditSession != session || !me.pathEditingActive )
                    return;
                if( _res.has_value() ) {
                    [me cancelPathEditingRestoreFocus:true];
                    return;
                }
                if( nc::IsCancellation(_res.error()) )
                    return;
                const std::string reason = _res.error().LocalizedFailureReason();
                NSString *const msg = reason.empty() ? NSLocalizedString(@"Folder not found", "Inline path bar error")
                                                     : [NSString stringWithUTF8StdString:reason];
                [me->m_View showPathEditError:msg];
                NSBeep();
            });
        });
}

- (bool)cancelFullPathSelectionIfActive
{
    if( !self.fullPathSelectionActive )
        return false;
    [self endFullPathSelectionUI];
    if( m_View.window != nil && self.defaultResponder != nil )
        [m_View.window makeFirstResponder:self.defaultResponder];
    return true;
}

- (void)invalidate
{
    ++m_EditSession;
    [self removeOutsideClickMonitorIfNeeded];
}

- (void)refreshPathBarContent
{
    if( self.fullPathSelectionActive || self.pathEditingActive )
        return;

    NCPanelBreadcrumbsView *const breadcrumbs_view = m_View.breadcrumbsView;
    breadcrumbs_view.hoveredSegmentIndex = -1;
    breadcrumbs_view.crumbFont = m_Font ?: [NSFont systemFontOfSize:13.];
    breadcrumbs_view.textColor = m_TextColor ?: NSColor.textColor;
    breadcrumbs_view.linkColor = breadcrumbs_view.textColor;
    breadcrumbs_view.separatorColor = m_SeparatorColor ?: NSColor.secondaryLabelColor;
    breadcrumbs_view.hoverFillColor = m_HoverFillColor;
    breadcrumbs_view.hoverPadX = m_HoverPadX;
    breadcrumbs_view.hoverPadY = m_HoverPadY;
    breadcrumbs_view.hoverCornerRadius = m_HoverCornerRadius;
    breadcrumbs_view.separatorVerticalNudgeCoefficient = m_SeparatorVerticalNudgeCoefficient;

    if( !m_Breadcrumbs.empty() ) {
        [breadcrumbs_view setBreadcrumbs:m_Breadcrumbs];
        breadcrumbs_view.crumbDelegate = self;
    }
    else {
        [breadcrumbs_view setBreadcrumbs:NCPlainPathBreadcrumbs(m_PlainPath ?: @"")];
        breadcrumbs_view.crumbDelegate = nil;
    }
    [m_View exitFullPathSelection];
}

- (void)removeOutsideClickMonitorIfNeeded
{
    if( m_OutsideClickMonitor != nil ) {
        [NSEvent removeMonitor:m_OutsideClickMonitor];
        m_OutsideClickMonitor = nil;
    }
}

- (void)handleOutsideMouseDownWhileFullPathSelection:(NSEvent *)event
{
    if( !self.fullPathSelectionActive && !self.pathEditingActive )
        return;

    NSWindow *const event_window = event.window;
    if( event_window == nil )
        return;
    if( event_window != m_View.window ) {
        if( self.pathEditingActive )
            [self cancelPathEditingRestoreFocus:false];
        else
            [self cancelFullPathSelectionIfActive];
        return;
    }

    const NSPoint point = event.locationInWindow;
    const NSRect bar_in_window = [m_View convertRect:m_View.bounds toView:nil];
    if( NSPointInRect(point, bar_in_window) )
        return;

    if( self.pathEditingActive )
        [self cancelPathEditingRestoreFocus:false];
    else
        [self cancelFullPathSelectionIfActive];
}

- (void)beginFullPathSelection
{
    if( m_Breadcrumbs.empty() )
        return;

    [self removeOutsideClickMonitorIfNeeded];

    m_View.breadcrumbsView.hoveredSegmentIndex = -1;
    _fullPathSelectionActive = true;
    [m_View enterFullPathSelectionWithString:(m_FullPathForSelection ?: @"")
                                        font:(m_Font ?: [NSFont systemFontOfSize:13.])textColor
                                            :(m_TextColor ?: NSColor.textColor)];

    [self installOutsideClickMonitor];
}

- (void)endFullPathSelectionUI
{
    [self removeOutsideClickMonitorIfNeeded];
    _fullPathSelectionActive = false;
    [self refreshPathBarContent];
}

- (nullable NSString *)posixPathForContextMenuAtPoint:(NSPoint)pointInBreadcrumbsCoords
{
    if( self.fullPathSelectionActive || self.pathEditingActive )
        return nil;

    NCPanelBreadcrumbsView *const breadcrumbs_view = m_View.breadcrumbsView;
    if( m_Breadcrumbs.empty() )
        return nil; // no real path to act on in plain/non-interactive mode
    return [breadcrumbs_view posixPathAtViewPoint:pointInBreadcrumbsCoords
                                fallbackPOSIXPath:m_POSIXPathForActions
                                        plainPath:m_PlainPath];
}

- (NSMenu *)contextMenuForPOSIXPath:(NSString *)path
{
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    auto add = ^(NSString *title, nc::panel::NCPanelPathBarContextCommand command) {
      NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:title
                                                          action:@selector(handleContextMenuItem:)
                                                   keyEquivalent:@""];
      item.target = self;
      item.tag = static_cast<NSInteger>(command);
      item.representedObject = path;
      [menu addItem:item];
    };
    add(NSLocalizedString(@"Open", @"Path bar context: open directory in panel"),
        nc::panel::NCPanelPathBarContextCommand::Open);
    add(NSLocalizedString(@"Open in New Tab", @"Path bar context: open directory in a new tab"),
        nc::panel::NCPanelPathBarContextCommand::OpenInNewTab);
    if( m_IsNativeFS ) {
        NSString *const term_title =
            self.externalTerminalMenuTitleProvider
                ? self.externalTerminalMenuTitleProvider()
                : NSLocalizedStringFromTable(@"Open in Terminal",
                                             @"FilePanelsContextMenu",
                                             "Menu item title for opening a folder in the default external terminal");
        add(term_title, nc::panel::NCPanelPathBarContextCommand::OpenInTerminal);
    }
    [menu addItem:[NSMenuItem separatorItem]];
    add(NSLocalizedString(@"Copy Path", @"Path bar context: copy POSIX path"),
        nc::panel::NCPanelPathBarContextCommand::CopyPath);
    if( self.editContextProvider && self.editNavigationHandler ) {
        [menu addItem:[NSMenuItem separatorItem]];
        add(NSLocalizedString(@"Edit Path…", @"Path bar context: edit path inline"),
            nc::panel::NCPanelPathBarContextCommand::EditPath);
    }
    return menu;
}

- (void)handleContextMenuItem:(NSMenuItem *)item
{
    const auto cmd = static_cast<nc::panel::NCPanelPathBarContextCommand>(item.tag);
    if( cmd == nc::panel::NCPanelPathBarContextCommand::EditPath ) {
        [self beginPathEditing];
        return;
    }
    NSString *const path = nc::objc_cast<NSString>(item.representedObject);
    if( path.length == 0 || !self.contextMenuAction )
        return;
    self.contextMenuAction(path, cmd);
}

- (void)activateOwningPanelIfNeeded
{
    if( m_View.window != nil && self.defaultResponder != nil )
        [m_View.window makeFirstResponder:self.defaultResponder];
}

- (void)breadcrumbsViewWillHandleMouseDown:(NCPanelBreadcrumbsView *) [[maybe_unused]] view
{
    [self activateOwningPanelIfNeeded];
}

- (void)breadcrumbsView:(NCPanelBreadcrumbsView *) [[maybe_unused]] view didActivatePOSIXPath:(NSString *)path
{
    if( path.length == 0 )
        return;
    const char *const raw = path.UTF8String;
    if( raw == nullptr )
        return;
    if( self.navigateToVFSPathCallback )
        self.navigateToVFSPathCallback(std::string{raw});
}

- (void)breadcrumbsViewDidActivateCurrentSegment:(NCPanelBreadcrumbsView *) [[maybe_unused]] view
{
    [self beginFullPathSelection];
}

- (void)breadcrumbsViewDidRequestFullPathSelection:(NCPanelBreadcrumbsView *) [[maybe_unused]] view
{
    [self beginFullPathSelection];
}

- (void)breadcrumbsViewDidClickEmptySpace:(NCPanelBreadcrumbsView *) [[maybe_unused]] view
{
    [self beginPathEditing];
}

@end
