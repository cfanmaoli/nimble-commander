// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Viewer/ArchiveTree.h>

#define PREFIX "ArchiveTree "

using nc::vfs::ArchiveInspectionEntry;
using nc::viewer::BuildArchiveTree;
using nc::viewer::ComputeAutoExpandNodes;
using nc::viewer::ComputeCompressionSavingsPercent;
using nc::viewer::FilterArchiveTree;

TEST_CASE(PREFIX "Synthesizes missing dirs, aggregates sizes, and sorts dirs-first case-insensitively")
{
    const std::vector<ArchiveInspectionEntry> entries{
        {.path = "zeta.txt", .uncompressed_size = 10},
        {.path = "Alpha/b.txt", .uncompressed_size = 20},
        {.path = "Alpha/a.txt", .uncompressed_size = 30},
        {.path = "alpha", .uncompressed_size = 0, .mtime = 12345, .is_dir = true},
        {.path = "Alpha", .uncompressed_size = 0, .mtime = 99999, .is_dir = true},
        {.path = "beta/nested/file.bin", .uncompressed_size = 100, .is_encrypted = true},
    };

    const auto tree = BuildArchiveTree(entries);
    REQUIRE(tree.root != nullptr);
    CHECK(tree.total_files == 4);
    CHECK(tree.total_dirs == 4); // alpha, Alpha, beta, beta/nested
    CHECK(tree.total_uncompressed_size == 160);
    CHECK(tree.has_encrypted_entries);

    // Folders come before files; zeta.txt is last.
    REQUIRE(tree.root->children.size() == 4);
    CHECK(tree.root->children[0]->is_dir);
    CHECK(tree.root->children[1]->is_dir);
    CHECK(tree.root->children[2]->is_dir);
    CHECK_FALSE(tree.root->children[3]->is_dir);
    CHECK(tree.root->children[3]->name == "zeta.txt");

    // Find "Alpha" directory and verify aggregated stats and child ordering.
    const auto *alpha =
        tree.root->children[0]->name == "Alpha" ? tree.root->children[0].get() : tree.root->children[1].get();
    CHECK(alpha->mtime == 99999);
    CHECK(alpha->size == 50);
    CHECK(alpha->descendant_files == 2);
    REQUIRE(alpha->children.size() == 2);
    CHECK(alpha->children[0]->name == "a.txt");
    CHECK(alpha->children[1]->name == "b.txt");
}

TEST_CASE(PREFIX "ComputeAutoExpandNodes follows single-child directory chains")
{
    const std::vector<ArchiveInspectionEntry> single_chain{
        {.path = "root-pkg/inner/a.txt", .uncompressed_size = 1},
        {.path = "root-pkg/inner/b.txt", .uncompressed_size = 2},
    };
    const auto tree1 = BuildArchiveTree(single_chain);
    const auto expand1 = ComputeAutoExpandNodes(tree1, 2);
    REQUIRE(expand1.size() == 2);
    CHECK(expand1[0]->full_path == "root-pkg");
    CHECK(expand1[1]->full_path == "root-pkg/inner");

    const auto expand_one = ComputeAutoExpandNodes(tree1, 1);
    REQUIRE(expand_one.size() == 1);
    CHECK(expand_one[0]->full_path == "root-pkg");

    const std::vector<ArchiveInspectionEntry> multi_root{
        {.path = "a/file.txt", .uncompressed_size = 1},
        {.path = "b/file.txt", .uncompressed_size = 2},
    };
    CHECK(ComputeAutoExpandNodes(BuildArchiveTree(multi_root)).empty());

    const std::vector<ArchiveInspectionEntry> single_file{
        {.path = "only.txt", .uncompressed_size = 1},
    };
    CHECK(ComputeAutoExpandNodes(BuildArchiveTree(single_file)).empty());
}

TEST_CASE(PREFIX "ComputeCompressionSavingsPercent handles edge cases")
{
    CHECK(ComputeCompressionSavingsPercent(25, 100) == 75);
    CHECK(ComputeCompressionSavingsPercent(1, 1000) == 99);
    CHECK(ComputeCompressionSavingsPercent(100, 100) == std::nullopt);
    CHECK(ComputeCompressionSavingsPercent(120, 100) == std::nullopt);
    CHECK(ComputeCompressionSavingsPercent(50, 0) == std::nullopt);
}

TEST_CASE(PREFIX "FilterArchiveTree matches case-insensitively and preserves ancestors")
{
    const std::vector<ArchiveInspectionEntry> entries{
        {.path = "src/core/Engine.cpp", .uncompressed_size = 100},
        {.path = "src/ui/Window.mm", .uncompressed_size = 200},
        {.path = "docs/README.md", .uncompressed_size = 50},
    };
    const auto full = BuildArchiveTree(entries);

    const auto empty_query = FilterArchiveTree(full, "");
    CHECK(empty_query.total_files == 3);
    CHECK(empty_query.total_dirs == 4);

    const auto filtered = FilterArchiveTree(full, "engine");
    CHECK(filtered.total_files == 1);
    CHECK(filtered.total_dirs == 2); // src, src/core
    REQUIRE(filtered.root->children.size() == 1);
    CHECK(filtered.root->children[0]->name == "src");
    CHECK(filtered.root->children[0]->children[0]->name == "core");
    CHECK(filtered.root->children[0]->children[0]->children[0]->name == "Engine.cpp");

    const auto none = FilterArchiveTree(full, "does-not-exist");
    CHECK(none.total_files == 0);
    CHECK(none.total_dirs == 0);
}

TEST_CASE(PREFIX "Handles very deep nesting iteratively without stack overflow")
{
    constexpr size_t kDepth = 2000;
    std::string deep_path;
    deep_path.reserve((kDepth * 3) + 16);
    for( size_t i = 0; i < kDepth; ++i )
        deep_path += "d/";
    deep_path += "leaf.txt";

    const std::vector<ArchiveInspectionEntry> entries{
        {.path = deep_path, .uncompressed_size = 42},
    };
    const nc::viewer::ArchiveTreeLimits unlimited{.max_nodes = 0, .max_depth = 0, .max_path_bytes = 0};
    auto tree = BuildArchiveTree(entries, unlimited);
    REQUIRE(tree.root != nullptr);
    CHECK_FALSE(tree.truncated);
    CHECK(tree.total_dirs == kDepth);
    CHECK(tree.total_files == 1);
    CHECK(tree.total_uncompressed_size == 42);

    const auto filtered = FilterArchiveTree(tree, "leaf");
    CHECK(filtered.total_dirs == kDepth);
    CHECK(filtered.total_files == 1);
    CHECK(filtered.total_uncompressed_size == 42);
}

TEST_CASE(PREFIX "Enforces ArchiveTreeLimits for depth, path bytes, and node count")
{
    using nc::viewer::ArchiveTreeLimits;

    SECTION("Depth and path-byte limits skip oversized entries and set truncated")
    {
        const std::vector<ArchiveInspectionEntry> entries{
            {.path = "ok/file.txt", .uncompressed_size = 10},
            {.path = "a/b/c/d/too_deep.txt", .uncompressed_size = 20},
            {.path = "this_entry_path_is_definitely_too_long_for_limit.txt", .uncompressed_size = 30},
        };
        const ArchiveTreeLimits limits{.max_nodes = 100, .max_depth = 3, .max_path_bytes = 24};
        const auto tree = BuildArchiveTree(entries, limits);
        CHECK(tree.truncated);
        CHECK(tree.total_dirs == 1);
        CHECK(tree.total_files == 1);
        CHECK(tree.total_uncompressed_size == 10);

        const auto filtered = FilterArchiveTree(tree, "file");
        CHECK(filtered.truncated);
        CHECK(filtered.total_files == 1);
        const auto empty_filter = FilterArchiveTree(tree, "");
        CHECK(empty_filter.truncated);
    }

    SECTION("Node limit bounds synthesized parent directories and files")
    {
        const std::vector<ArchiveInspectionEntry> entries{
            {.path = "d1/a.txt", .uncompressed_size = 1},
            {.path = "d2/b.txt", .uncompressed_size = 2},
            {.path = "d3/c.txt", .uncompressed_size = 3},
        };
        // d1 + a.txt = 2 nodes, d2 + b.txt = 4 nodes; d3 + c.txt needs 2 more -> exceeds max_nodes=4
        const ArchiveTreeLimits limits{.max_nodes = 4, .max_depth = 64, .max_path_bytes = 4096};
        const auto tree = BuildArchiveTree(entries, limits);
        CHECK(tree.truncated);
        CHECK(tree.total_dirs == 2);
        CHECK(tree.total_files == 2);
    }
}

#undef PREFIX
