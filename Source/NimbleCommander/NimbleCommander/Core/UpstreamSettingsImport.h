// Copyright (C) 2026 cfanmaoli. Subject to GNU General Public License version 3.
#pragma once

#include <filesystem>
#include <optional>
#include <string>
#include <vector>

// Support for migrating settings from the original Nimble Commander app, whose support directory is
// "~/Library/Application Support/Nimble Commander" (NC Fork uses ".../NC Fork", and older fork
// releases used ".../Nimble Commander-Fork").
//
// The running app cannot copy the files directly into its own Config/State directories: the old
// process commits its in-memory defaults on termination and would overwrite them. Instead the data
// is staged next to them and applied by the next launch *before* the config objects are created.
namespace nc::upstream {

// Atomically migrates the legacy fork support directory ("<root>/Nimble Commander-Fork") into
// _target_support_dir when _target_support_dir does not yet contain user files.
// Safe to call repeatedly before Config/State/LanguagePacks initialize.
bool MigrateLegacyForkSupportDirectory(const std::filesystem::path &_app_support_root,
                                       const std::filesystem::path &_target_support_dir,
                                       std::string &_error);

struct ImportPlan {
    std::filesystem::path source_root;
    std::vector<std::filesystem::path> relative_paths;
};

// Locates the original app's settings (non-sandboxed and App Store container locations).
std::optional<ImportPlan> Discover(const std::filesystem::path &_fork_support_dir);
std::optional<ImportPlan> DiscoverIn(const std::filesystem::path &_home,
                                     const std::filesystem::path &_fork_support_dir);

bool HasPendingImport(const std::filesystem::path &_fork_support_dir);
// Validates the JSON files and copies them below <fork_support>/.pending-upstream-import.
bool StagePendingImport(const ImportPlan &_plan, const std::filesystem::path &_fork_support_dir, std::string &_error);
// Applies a staged import. Must be called before the Config/State objects are created.
// Sets *_applied to true when staged files were actually committed, false when there was nothing
// to import or when validation/commit failed.
bool ApplyPendingImport(const std::filesystem::path &_fork_support_dir, std::string &_error, bool *_applied = nullptr);

// Shows a confirmation alert for the discovered settings and, when accepted, stages them and
// relaunches the app. Used by Preferences -> General.
void PromptToImport(const std::filesystem::path &_fork_support_dir);

} // namespace nc::upstream
