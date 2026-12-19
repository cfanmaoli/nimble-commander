// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <memory>

class ExternalEditorsStorage;

namespace nc {

class ThemesManager;

namespace config {
class Config;
}

namespace utility {
class ActionsShortcutsManager;
class FSEventsFileUpdate;
class NativeFSManager;
class TemporaryFileStorage;
} // namespace utility

namespace panel {
class ExternalToolsStorage;
class PanelViewLayoutsStorage;
class TagsStorage;
} // namespace panel

namespace vfs {
class NativeHost;
}

/**
 * Non-owning dependency-injection bundle of core application services.
 * All referenced objects are owned by NCAppDelegate and remain alive for the lifetime of the app.
 */
struct AppServices {
    config::Config &global_config;
    config::Config &state_config;
    ThemesManager &themes_manager;
    const std::shared_ptr<panel::PanelViewLayoutsStorage> &panel_layouts;
    panel::TagsStorage &tags_storage;
    utility::NativeFSManager &native_fs_manager;
    utility::TemporaryFileStorage &temporary_file_storage;
    utility::FSEventsFileUpdate &fs_events_file_update;
    vfs::NativeHost &native_host;
    const std::shared_ptr<vfs::NativeHost> &native_host_ptr;
    panel::ExternalToolsStorage &external_tools;
    ExternalEditorsStorage &external_editors;
    utility::ActionsShortcutsManager &actions_shortcuts_manager;
};

} // namespace nc
