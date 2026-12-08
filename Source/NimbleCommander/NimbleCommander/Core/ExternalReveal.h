// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once
#include <chrono>
#include <cstdint>
#include <memory>

// Where Nimble Commander-Fork shows folders and items that other apps send to it: the "Reveal in
// Nimble Commander-Fork" and "Open Folder in Nimble Commander-Fork" services, files dropped on the
// Dock icon and `open -a "Nimble Commander-Fork" <path>`.

namespace nc::panel {
struct DirectoryChangeRequest;
}

#ifdef __OBJC__
@class NCMainWindowController;
#endif

namespace nc::core {

// Values of g_ConfigExternalRevealTarget, matching the tags of the popup in Preferences > General.
enum class ExternalRevealTarget : std::uint8_t {
    NewTab = 0,     // a new tab in the last active pane of the frontmost window
    CurrentTab = 1, // the current tab of that pane
    NewWindow = 2   // a new window
};

inline constexpr const char *g_ConfigExternalRevealTarget = "filePanel.general.externalRevealTarget";

// Unknown values fall back to the default, a new tab.
inline ExternalRevealTarget ExternalRevealTargetFromConfigValue(int _value) noexcept
{
    switch( _value ) {
        case static_cast<int>(ExternalRevealTarget::CurrentTab):
            return ExternalRevealTarget::CurrentTab;
        case static_cast<int>(ExternalRevealTarget::NewWindow):
            return ExternalRevealTarget::NewWindow;
        default:
            return ExternalRevealTarget::NewTab;
    }
}

// The file panels window an external request would go to.
enum class ExternalRevealWindow : std::uint8_t {
    None,          // no window shows file panels
    Existing,      // the frontmost window showing file panels
    OpenedAtLaunch // the window the app opened for itself at launch, moments ago, e.g. when Finder started the
                   // app for this request
};

struct ExternalRevealPlan {
    // Use the frontmost file panels window; otherwise open a new window.
    bool use_frontmost_window = false;
    // Open a new tab in that window's last active pane; otherwise navigate its current tab.
    bool open_new_tab = false;

    bool operator==(const ExternalRevealPlan &) const noexcept = default;
};

// A window opened for the request already shows it in its first tab, so it never gets an extra tab. The window
// the app opened at launch stands in for the new window, so a request that started the app opens one window.
inline ExternalRevealPlan PlanExternalReveal(ExternalRevealTarget _target, ExternalRevealWindow _window) noexcept
{
    if( _window == ExternalRevealWindow::None )
        return {.use_frontmost_window = false, .open_new_tab = false};
    if( _target == ExternalRevealTarget::NewWindow ) {
        if( _window == ExternalRevealWindow::OpenedAtLaunch ) // it may show the saved tabs: keep them
            return {.use_frontmost_window = true, .open_new_tab = true};
        return {.use_frontmost_window = false, .open_new_tab = false};
    }
    return {.use_frontmost_window = true, .open_new_tab = _target == ExternalRevealTarget::NewTab};
}

// How long after launch the app's own window still counts as opened for a pending request.
inline constexpr std::chrono::seconds g_ExternalRevealLaunchGrace{10};

// Shows the request in the window and pane chosen by the setting. Main thread only.
void RevealExternally(const std::shared_ptr<panel::DirectoryChangeRequest> &_request);

#ifdef __OBJC__
// Records the window the app opened for itself because there was none to restore. Main thread only.
void NoteWindowOpenedAtLaunch(NCMainWindowController *_window);
#endif

} // namespace nc::core
