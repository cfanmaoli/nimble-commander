// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS.h>
#include <Base/Error.h>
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
    SizeDiffers,    // both are regular files with the same modification time but different sizes
    ContentDiffers, // both are regular files with the same time and size but different bytes (content check only)
    LinkDiffers,    // both are symlinks pointing to different targets
    TypeDiffers,    // different kinds of items: folder, regular file, symlink or a special file
    NameClash,      // one side has several items whose names differ only in case or Unicode normalization,
                    // which the other side cannot tell apart
    Unreadable,     // a folder, a file (content check) or a symlink target present on both sides could not be read
    Same            // no difference found: same files, same symlink targets, or folders on both sides
};

enum class Kind : uint8_t {
    Folder,
    RegularFile,
    Symlink,
    Special // FIFOs, sockets, devices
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
    std::string error; // for Unreadable: why the folder could not be read
    // For items present on one side only: the relative folder on the other side where a copy would go, with that
    // side's spelling (which may differ in case or Unicode normalization from this side's).
    std::string other_side_dir;
};

struct Options {
    // Modification times closer than this are treated as equal: file systems store them with different
    // precision (FAT has 2 seconds, many network file systems whole seconds).
    time_t time_tolerance = 2;
    // Compare the bytes of regular files that have the same time and size.
    bool compare_contents = false;
    // Folders on both sides are reported as Same entries too, which makes the result a complete tree.
    bool report_common_folders = false;
    // Match names case-insensitively. Should be set when either side is case-insensitive (the macOS default),
    // where "Report.txt" and "report.txt" are the same file. Names are always compared in Unicode normalization
    // form C, as macOS treats "café" in its composed and decomposed forms as the same name.
    bool case_insensitive = true;
    // Polled between items and while reading files; return true to stop.
    std::function<bool()> cancel;
    // Called with the relative path of each folder before it is read.
    std::function<void(const std::string &_relative_dir)> progress;
};

// Compares two folder trees, which may live on different VFS hosts. Folders that exist on only one side are
// reported as a single entry and not descended into. Symlinks are compared by their targets and never followed;
// special files are never opened. A subfolder that can't be read is reported as Unreadable and the comparison
// goes on. Entries are ordered depth-first, with the items of each folder sorted by name.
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

// A fresh listing of a folder with its items indexed by matching key, for checking before a copy whether the
// items still are what the comparison saw.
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

struct CopyRootIdentity {
    std::optional<std::string> link_target;
    std::optional<uint64_t> inode;
    std::optional<int32_t> device;
    bool operator==(const CopyRootIdentity &) const = default;
};

std::optional<CopyRootIdentity>
IdentifyCopyRoot(VFSHost &_host, std::string_view _root, const VFSCancelChecker &_cancel);

// Verify the selected root and check that every component below it is still a real directory.
bool CopyDirectoryIsSafe(VFSHost &_host,
                         std::string_view _root,
                         const std::optional<CopyRootIdentity> &_identity,
                         std::string_view _directory,
                         const VFSCancelChecker &_cancel);

// True for the differences which "Copy to the right" acts upon: items missing on the right, newer on the left,
// or of the same time but different size, contents or symlink target. Items newer on the right, type clashes,
// name clashes and unreadable folders are never copied.
bool CopiesToRight(Difference _difference) noexcept;

// The mirror image of CopiesToRight().
bool CopiesToLeft(Difference _difference) noexcept;

// Which way "Sync both ways" copies an item: only missing and newer items move, in their direction. Ambiguous
// items are left alone.
enum class SyncDirection : uint8_t {
    None,
    ToRight,
    ToLeft
};
SyncDirection SyncBothWays(Difference _difference) noexcept;

// How a copy should treat an item that already exists at the destination when the copy runs, given the
// difference the comparison found. Missing items must still be missing (anything that appeared since the scan is
// skipped), newer items only replace older ones, and ambiguous items ask.
enum class ExistingItemPolicy : uint8_t {
    Skip,
    ReplaceIfOlder,
    Ask
};
ExistingItemPolicy PolicyForCopy(Difference _difference) noexcept;

} // namespace nc::panel::deep_compare
