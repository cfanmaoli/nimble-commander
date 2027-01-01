// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/ArchiveInspection.h>
#include <cstddef>
#include <cstdint>
#include <ctime>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace nc::viewer {

struct ArchiveTreeNode {
    ArchiveTreeNode() = default;
    ArchiveTreeNode(const ArchiveTreeNode &) = delete;
    ArchiveTreeNode &operator=(const ArchiveTreeNode &) = delete;
    ArchiveTreeNode(ArchiveTreeNode &&) noexcept = default;
    ArchiveTreeNode &operator=(ArchiveTreeNode &&) noexcept = default;
    ~ArchiveTreeNode();

    std::string name;      // single path component
    std::string full_path; // normalized path within archive, e.g. "src/main.cpp"
    uint64_t size = 0;     // file uncompressed size, or aggregated subtree size for directories
    time_t mtime = 0;      // Unix seconds, 0 when unknown
    bool is_dir = false;
    bool is_symlink = false;
    bool is_encrypted = false;
    std::string symlink_target;
    size_t descendant_files = 0;
    size_t descendant_dirs = 0;
    std::vector<std::unique_ptr<ArchiveTreeNode>> children;
};

struct ArchiveTreeLimits {
    size_t max_nodes = 25'000;
    size_t max_depth = 64;
    size_t max_path_bytes = 4'096;
};

struct ArchiveTree {
    std::unique_ptr<ArchiveTreeNode> root;
    size_t total_files = 0;
    size_t total_dirs = 0;
    uint64_t total_uncompressed_size = 0;
    bool has_encrypted_entries = false;
    bool truncated = false;
};

// Builds a normalized, sorted directory tree from flat archive inspection entries.
// Synthesizes missing parent directories, merges duplicate explicit directory entries,
// aggregates subtree sizes/counts onto folder nodes, sorts directories-first case-insensitively,
// and bounds path length, directory nesting depth, and total allocated nodes.
[[nodiscard]] ArchiveTree BuildArchiveTree(std::span<const nc::vfs::ArchiveInspectionEntry> _entries,
                                           const ArchiveTreeLimits &_limits = {});

// Returns a list of directory nodes to auto-expand (following single-child directory chains up to _max_depth).
[[nodiscard]] std::vector<const ArchiveTreeNode *> ComputeAutoExpandNodes(const ArchiveTree &_tree,
                                                                          size_t _max_depth = 2);

// Returns integer compression savings percentage (0..99), or std::nullopt if unknown or not smaller.
[[nodiscard]] std::optional<int> ComputeCompressionSavingsPercent(uint64_t _compressed,
                                                                  uint64_t _uncompressed) noexcept;

// Produces a filtered copy of _source matching _query (case-insensitive substring on name or full_path),
// preserving ancestor directories and recomputing counts.
[[nodiscard]] ArchiveTree FilterArchiveTree(const ArchiveTree &_source, std::string_view _query);

} // namespace nc::viewer
