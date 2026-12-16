// Copyright (C) 2026 The Das Commander contributors and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS.h>
#include <Base/Error.h>
#include <Utility/FileMask.h>
#include <cstdint>
#include <ctime>
#include <expected>
#include <functional>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace nc::panel::deep_compare {

// How the items that sit under the same relative path on both sides (or on only one side) differ.
enum class Difference : uint8_t {
    LeftOnly,       // the item exists only on the left
    RightOnly,      // the item exists only on the right
    LeftNewer,      // both are regular files, the left one was modified later
    RightNewer,     // both are regular files, the right one was modified later
    SizeDiffers,    // both are regular files with different sizes (equal time or ignore_date)
    ContentDiffers, // both are regular files with equal size but different bytes (content check only)
    LinkDiffers,    // both are symlinks pointing to different targets
    TypeDiffers,    // different kinds of items: folder, regular file, symlink or a special file
    NameClash,      // one side has several items whose names differ only in case or Unicode normalization,
                    // which the other side cannot tell apart
    Unreadable,     // a folder, a file (content check) or a symlink target could not be read
    Same            // no difference found: same files, same symlink targets, or folders on both sides
};

enum class Kind : uint8_t {
    Folder,
    RegularFile,
    Symlink,
    Special // FIFOs, sockets, devices
};

// Wildcard filter supporting Total Commander "include | exclude" syntax.
// Patterns inside each part are separated by ';' or ','. '*.*' is normalized to '*'.
// Exclude patterns ending with '/' match directories only; other exclude patterns match both files and directories.
class FilterSpec
{
public:
    FilterSpec() noexcept = default;
    static FilterSpec Parse(std::string_view _spec);

    [[nodiscard]] bool MatchesFile(std::string_view _filename) const noexcept;
    [[nodiscard]] bool IsDirectoryExcluded(std::string_view _dirname) const noexcept;
    [[nodiscard]] bool IsUnrestricted() const noexcept;

private:
    bool m_MatchAllIncludes = true;
    utility::FileMask m_IncludeMask;
    bool m_HasFileExcludes = false;
    utility::FileMask m_FileExcludeMask;
    bool m_HasDirExcludes = false;
    utility::FileMask m_DirExcludeMask;
};

// The attributes of an item on one side.
struct Side {
    std::string path; // relative to the compared folder, '/'-separated, no leading slash, with this side's spelling
    Kind kind = Kind::RegularFile;
    std::optional<uint64_t> size;
    std::optional<time_t> mtime;
    std::optional<std::string> symlink_target; // only for symlinks; empty if it could not be read
};

struct Entry {
    // Relative path for display: the left spelling if the item exists on the left, otherwise the right one.
    std::string path;
    Difference difference = Difference::Same;
    std::optional<Side> left;
    std::optional<Side> right;
    std::string error; // for Unreadable: why the folder or file could not be read
    // For items present on one side only: the relative folder on the other side where a copy would go, with that
    // side's spelling (which may differ in case or Unicode normalization from this side's, or may not exist yet
    // when expand_single_side_folders is enabled).
    std::string other_side_dir;
};

struct Options {
    // Modification times closer than this are treated as equal: file systems store them with different
    // precision (FAT has 2 seconds, many network file systems whole seconds).
    time_t time_tolerance = 2;
    // Compare the bytes of regular files that have the same size. Equal bytes classify as Same even if dates differ.
    bool compare_contents = false;
    // Ignore modification time differences when classifying regular files.
    bool ignore_date = false;
    // Descend into subdirectories. When false, only top-level items are compared.
    bool include_subfolders = true;
    // When true and include_subfolders is true, folders present on one side only are recursively expanded into
    // their constituent files (respecting filter_mask and include_empty_dirs).
    bool expand_single_side_folders = false;
    // When expand_single_side_folders is true, include single-side empty folders as Folder entries.
    bool include_empty_dirs = false;
    // Folders on both sides are reported as Same entries too, which makes the result a complete tree.
    bool report_common_folders = false;
    // Match names case-insensitively. Should be set when either side is case-insensitive (the macOS default),
    // where "Report.txt" and "report.txt" are the same file. Names are always compared in Unicode normalization
    // form C, as macOS treats "café" in its composed and decomposed forms as the same name.
    bool case_insensitive = true;
    // Optional wildcard filter ("include | exclude"). Empty or "*" matches everything.
    std::string filter_mask;
    // Optional whitelist of top-level item names (for "Only selected in main window").
    std::vector<std::string> only_selected_names;
    // Polled between items and while reading files; return true to stop.
    std::function<bool()> cancel;
    // Called with the relative path of each folder before it is read.
    std::function<void(const std::string &_relative_dir)> progress;
};

// Compares two folder trees, which may live on different VFS hosts. Symlinks are compared by their targets and
// never followed; special files are never opened. A subfolder that can't be read is reported as Unreadable and
// the comparison goes on. Entries are ordered depth-first, with the items of each folder sorted by name.
// Fails only if one of the two root folders can't be read, or with ECANCELED if Options::cancel asked to stop.
std::expected<std::vector<Entry>, Error> Compare(VFSHost &_left_host,
                                                 const std::string &_left_dir,
                                                 VFSHost &_right_host,
                                                 const std::string &_right_dir,
                                                 const Options &_options);

// The name under which items on both sides are matched: Unicode normalization form C, case-folded if
// _fold_case. Names that aren't valid UTF-8 are matched byte by byte.
std::string MatchingKey(std::string_view _name, bool _fold_case);

// What the comparison records about item _index of a listing, by the same rules as Compare(), e.g. to check
// later whether the item changed. _relative_dir is prepended to its name to form Side::path.
Side SideOf(const VFSListing &_listing, unsigned _index, const std::string &_relative_dir);

// A fresh listing of a folder with its items indexed by matching key, for checking before a copy or delete
// whether the items still are what the comparison saw.
class FolderSnapshot
{
public:
    FolderSnapshot(VFSListingPtr _listing, bool _case_insensitive);
    // The items whose names match _name under the comparison's rule (Unicode form, case if insensitive).
    [[nodiscard]] std::span<const unsigned> Matching(std::string_view _name) const;
    [[nodiscard]] const VFSListing &Listing() const noexcept;
    [[nodiscard]] const VFSListingPtr &ListingPtr() const noexcept;

private:
    VFSListingPtr m_Listing;
    bool m_CaseInsensitive;
    std::unordered_map<std::string, std::vector<unsigned>> m_ByKey;
};

// Whether an item about to be copied still is what the comparison saw:
// - the source exists alone and under its name with the same kind, size, time and link target (folders: any time);
// - a destination item the comparison saw exists alone and under the same name, unchanged likewise;
// - a destination item the comparison didn't see is still missing, under any spelling.
// Returns the index of the source item in _source_folder's listing if so.
std::optional<unsigned> StillAsCompared(const FolderSnapshot &_source_folder,
                                        const Side &_source,
                                        const FolderSnapshot &_destination_folder,
                                        const std::optional<Side> &_destination,
                                        std::string_view _destination_name);

// Whether an item about to be deleted still exists alone in _folder with the exact same attributes as compared.
// Returns the index of the item in _folder's listing if so.
std::optional<unsigned> StillAsComparedForDelete(const FolderSnapshot &_folder, const Side &_target);

struct CopyRootIdentity {
    std::optional<std::string> link_target;
    std::optional<uint64_t> inode;
    std::optional<int32_t> device;
    bool operator==(const CopyRootIdentity &) const = default;
};

std::optional<CopyRootIdentity>
IdentifyCopyRoot(VFSHost &_host, std::string_view _root, const VFSCancelChecker &_cancel);

// Verify the selected root and check that every existing component below it up to _directory is a real directory.
bool CopyDirectoryIsSafe(VFSHost &_host,
                         std::string_view _root,
                         const std::optional<CopyRootIdentity> &_identity,
                         std::string_view _directory,
                         const VFSCancelChecker &_cancel);

// Verify the selected root and check that every existing component along _directory (which may have non-existent
// trailing components about to be created) is a real directory and not a symlink or regular file.
bool TargetPathIsSafeForCreation(VFSHost &_host,
                                 std::string_view _root,
                                 const std::optional<CopyRootIdentity> &_identity,
                                 std::string_view _directory,
                                 const VFSCancelChecker &_cancel);

// Legacy directional helpers retained for compatibility.
bool CopiesToRight(Difference _difference) noexcept;
bool CopiesToLeft(Difference _difference) noexcept;

enum class SyncDirection : uint8_t {
    None,
    ToRight,
    ToLeft
};
SyncDirection SyncBothWays(Difference _difference) noexcept;

enum class ExistingItemPolicy : uint8_t {
    Skip,
    ReplaceIfOlder,
    Overwrite,
    Ask
};
ExistingItemPolicy PolicyForCopy(Difference _difference) noexcept;

// --- Folder Synchronizer state machine ---

enum class SyncAction : uint8_t {
    None,
    CopyToRight,
    CopyToLeft,
    DeleteRight,
    DeleteLeft,
    DeleteBoth
};

SyncAction DefaultSyncAction(const Entry &_entry, bool _asymmetric, bool _left_writable, bool _right_writable) noexcept;

bool IsActionAllowed(const Entry &_entry, SyncAction _action, bool _left_writable, bool _right_writable) noexcept;

SyncAction NextSyncAction(const Entry &_entry,
                          SyncAction _current,
                          bool _asymmetric,
                          bool _left_writable,
                          bool _right_writable) noexcept;

struct DisplayFilter {
    bool show_to_right = true;
    bool show_equal = true;
    bool show_unequal = true;
    bool show_to_left = true;
    bool show_duplicates = true;
    bool show_singles = true;
};

bool MatchesDisplayFilter(const Entry &_entry, SyncAction _action, const DisplayFilter &_filter) noexcept;

enum class DisplaySortColumn : uint8_t {
    LeftName,
    LeftSize,
    LeftDate,
    Action,
    RightDate,
    RightSize,
    RightName
};

struct DisplayRow {
    bool is_group_header = false;
    std::string group_dir;
    size_t entry_index = 0;
};

std::vector<DisplayRow> BuildDisplayRows(std::span<const Entry> _entries,
                                         std::span<const SyncAction> _actions,
                                         const DisplayFilter &_filter,
                                         DisplaySortColumn _sort_column,
                                         bool _ascending);

struct SyncStats {
    size_t total_items = 0;
    size_t same_count = 0;
    size_t different_count = 0;
    size_t left_only_count = 0;
    size_t right_only_count = 0;

    size_t copy_to_right_files = 0;
    size_t copy_to_right_dirs = 0;
    uint64_t copy_to_right_bytes = 0;

    size_t copy_to_left_files = 0;
    size_t copy_to_left_dirs = 0;
    uint64_t copy_to_left_bytes = 0;

    size_t delete_right_files = 0;
    size_t delete_right_dirs = 0;
    uint64_t delete_right_bytes = 0;

    size_t delete_left_files = 0;
    size_t delete_left_dirs = 0;
    uint64_t delete_left_bytes = 0;

    [[nodiscard]] size_t TotalPendingActions() const noexcept
    {
        return copy_to_right_files + copy_to_right_dirs + copy_to_left_files + copy_to_left_dirs + delete_right_files +
               delete_right_dirs + delete_left_files + delete_left_dirs;
    }
};

SyncStats ComputeSyncStats(std::span<const Entry> _entries,
                           std::span<const SyncAction> _actions,
                           std::span<const size_t> _actionable_indices) noexcept;

} // namespace nc::panel::deep_compare
