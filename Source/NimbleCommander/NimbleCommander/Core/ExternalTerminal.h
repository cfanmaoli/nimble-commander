// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Config/Config.h>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#ifdef __OBJC__
#import <Cocoa/Cocoa.h>
#endif

namespace nc::core {

inline constexpr const char g_ConfigExternalTerminalPath[] = "terminal.externalTerminalPath";

struct ExternalTerminalApp {
    std::string display_name;
    std::string bundle_path;
    std::string bundle_id;
    bool is_system_default = false;

    bool operator==(const ExternalTerminalApp &) const noexcept = default;
};

enum class ExternalTerminalLaunchStrategy : std::uint8_t {
    OpenFolderURL = 0,
    Alacritty = 1,
    Rio = 2,
};

// Pure helper: picks the directory-opening strategy for a terminal bundle identifier.
[[nodiscard]] ExternalTerminalLaunchStrategy
ExternalTerminalLaunchStrategyForBundleID(std::string_view _bundle_id) noexcept;

// Pure helper: trims surrounding whitespace and trailing slashes (preserving "/").
[[nodiscard]] std::string NormalizeExternalTerminalPath(std::string_view _path);

// Pure helper: extracts a human-readable fallback app name from a path, stripping only a trailing ".app".
[[nodiscard]] std::string ExternalTerminalFallbackDisplayName(std::string_view _bundle_path);

// Pure helper: resolves a configured external terminal path against the system default and an
// existence predicate. Returns an empty string if the chosen target does not exist.
[[nodiscard]] std::string ResolveExternalTerminalPath(std::string_view _configured_path,
                                                      std::string_view _system_default_path,
                                                      const std::function<bool(std::string_view)> &_exists_fn);

// Returns a canonical filesystem key resolving symlinks and APFS case differences for deduplication/matching.
[[nodiscard]] std::string CanonicalExternalTerminalPathKey(std::string_view _path);

// Returns the path to macOS's built-in Terminal.app (resolved via Launch Services with fallbacks).
[[nodiscard]] std::string DefaultSystemTerminalPath();

// Inspects an .app bundle on disk and returns its metadata if it is a valid application bundle.
[[nodiscard]] std::optional<ExternalTerminalApp> InspectExternalTerminalApp(std::string_view _bundle_path);

// Resolves the configured external terminal (empty path falls back to DefaultSystemTerminalPath()).
[[nodiscard]] std::optional<ExternalTerminalApp> ResolveConfiguredExternalTerminal(std::string_view _configured_path);
[[nodiscard]] std::optional<ExternalTerminalApp> ResolveConfiguredExternalTerminal(const nc::config::Config &_config);

// Discovers installed known terminal emulators with system Terminal first, deduplicated by canonical path.
[[nodiscard]] std::vector<ExternalTerminalApp> DiscoverInstalledExternalTerminals();

// Returns true when _path is an existing local directory (following symlinks) and neither _path nor its
// symlink target is a macOS package (such as .app, .xcodeproj, .rtfd).
[[nodiscard]] bool IsOpenableTerminalFolderPath(std::string_view _path);

// Returns true when _path is an existing local directory (following symlinks), including navigated
// package directories (e.g. current panel directory or path bar breadcrumb).
[[nodiscard]] bool IsExistingLocalDirectoryPath(std::string_view _path);

#ifdef __OBJC__
NS_ASSUME_NONNULL_BEGIN
// Returns a localized menu title:
// - "Open in Terminal" when using the default system Terminal.app
// - "Open in <App>" when a custom external terminal is configured
[[nodiscard]] NSString *OpenInExternalTerminalMenuTitle(std::string_view _configured_path);
[[nodiscard]] NSString *OpenInExternalTerminalMenuTitle(const nc::config::Config &_config);

// Opens _directory_path in the configured external terminal. Must be called on the main thread.
// Returns true if the launch request was accepted and dispatched.
bool OpenDirectoryInExternalTerminal(std::string_view _directory_path,
                                     const nc::config::Config &_config,
                                     NSWindow *_Nullable _parent_window = nil);
NS_ASSUME_NONNULL_END
#endif

} // namespace nc::core
