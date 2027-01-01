// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include <Viewer/ArchiveTree.h>
#include <Base/UnorderedUtil.h>
#include <ankerl/unordered_dense.h>
#include <algorithm>
#include <cmath>

namespace nc::viewer {

ArchiveTreeNode::~ArchiveTreeNode()
{
    if( children.empty() )
        return;
    std::vector<std::unique_ptr<ArchiveTreeNode>> stack;
    stack.reserve(children.size());
    for( auto &child : children ) {
        if( child )
            stack.push_back(std::move(child));
    }
    children.clear();
    while( !stack.empty() ) {
        std::unique_ptr<ArchiveTreeNode> node = std::move(stack.back());
        stack.pop_back();
        for( auto &child : node->children ) {
            if( child )
                stack.push_back(std::move(child));
        }
        node->children.clear();
    }
}

namespace {
namespace archive_tree_detail {

std::string ASCIILowerCopy(std::string_view _sv)
{
    std::string out{_sv};
    std::ranges::transform(out, out.begin(), [](unsigned char _ch) {
        return (_ch >= 'A' && _ch <= 'Z') ? static_cast<char>(_ch - 'A' + 'a') : static_cast<char>(_ch);
    });
    return out;
}

bool ContainsSubstringCI(std::string_view _haystack, std::string_view _needle_lower) noexcept
{
    if( _needle_lower.empty() )
        return true;
    if( _haystack.size() < _needle_lower.size() )
        return false;
    const auto sub = std::ranges::search(_haystack, _needle_lower, [](unsigned char _a, unsigned char _b) {
        const unsigned char la = (_a >= 'A' && _a <= 'Z') ? (_a - 'A' + 'a') : _a;
        return la == _b;
    });
    return !sub.empty();
}

int CompareNamesCI(std::string_view _a, std::string_view _b) noexcept
{
    const size_t min_len = std::min(_a.size(), _b.size());
    for( size_t i = 0; i < min_len; ++i ) {
        const unsigned char ca = static_cast<unsigned char>(_a[i]);
        const unsigned char cb = static_cast<unsigned char>(_b[i]);
        const unsigned char la = (ca >= 'A' && ca <= 'Z') ? (ca - 'A' + 'a') : ca;
        const unsigned char lb = (cb >= 'A' && cb <= 'Z') ? (cb - 'A' + 'a') : cb;
        if( la != lb )
            return la < lb ? -1 : 1;
    }
    if( _a.size() != _b.size() )
        return _a.size() < _b.size() ? -1 : 1;
    return _a.compare(_b);
}

void FinalizeTree(ArchiveTreeNode &_root, const bool _sort_children)
{
    struct Frame {
        ArchiveTreeNode *node;
        bool expanded;
    };
    std::vector<Frame> stack;
    stack.push_back({.node = &_root, .expanded = false});

    while( !stack.empty() ) {
        Frame frame = stack.back();
        stack.pop_back();
        ArchiveTreeNode *const node = frame.node;
        if( !node->is_dir )
            continue;

        if( !frame.expanded ) {
            if( _sort_children ) {
                std::ranges::sort(
                    node->children,
                    [](const std::unique_ptr<ArchiveTreeNode> &_lhs, const std::unique_ptr<ArchiveTreeNode> &_rhs) {
                        if( _lhs->is_dir != _rhs->is_dir )
                            return _lhs->is_dir;
                        return CompareNamesCI(_lhs->name, _rhs->name) < 0;
                    });
            }
            stack.push_back({.node = node, .expanded = true});
            for( auto &child : node->children ) {
                if( child && child->is_dir )
                    stack.push_back({.node = child.get(), .expanded = false});
            }
            continue;
        }

        uint64_t total_size = 0;
        size_t files = 0;
        size_t dirs = 0;
        for( const auto &child : node->children ) {
            if( !child )
                continue;
            if( child->is_dir ) {
                ++dirs;
                dirs += child->descendant_dirs;
                files += child->descendant_files;
                total_size += child->size;
            }
            else {
                ++files;
                total_size += child->size;
            }
        }
        node->size = total_size;
        node->descendant_files = files;
        node->descendant_dirs = dirs;
    }
}

std::unique_ptr<ArchiveTreeNode> MakeNodeCopyMeta(const ArchiveTreeNode &_src)
{
    auto copy = std::make_unique<ArchiveTreeNode>();
    copy->name = _src.name;
    copy->full_path = _src.full_path;
    copy->size = _src.size;
    copy->mtime = _src.mtime;
    copy->is_dir = _src.is_dir;
    copy->is_symlink = _src.is_symlink;
    copy->is_encrypted = _src.is_encrypted;
    copy->symlink_target = _src.symlink_target;
    copy->descendant_files = _src.descendant_files;
    copy->descendant_dirs = _src.descendant_dirs;
    return copy;
}

std::unique_ptr<ArchiveTreeNode> CloneNodeSubtree(const ArchiveTreeNode &_src, bool *_has_encrypted_out = nullptr)
{
    auto root_copy = MakeNodeCopyMeta(_src);
    if( _has_encrypted_out && root_copy->is_encrypted )
        *_has_encrypted_out = true;

    struct Frame {
        const ArchiveTreeNode *src;
        ArchiveTreeNode *dst;
    };
    std::vector<Frame> stack;
    stack.push_back({.src = &_src, .dst = root_copy.get()});
    while( !stack.empty() ) {
        const Frame frame = stack.back();
        stack.pop_back();
        frame.dst->children.reserve(frame.src->children.size());
        for( const auto &child : frame.src->children ) {
            if( !child )
                continue;
            auto child_copy = MakeNodeCopyMeta(*child);
            if( _has_encrypted_out && child_copy->is_encrypted )
                *_has_encrypted_out = true;
            ArchiveTreeNode *const raw = child_copy.get();
            frame.dst->children.push_back(std::move(child_copy));
            if( !child->children.empty() )
                stack.push_back({.src = child.get(), .dst = raw});
        }
    }
    return root_copy;
}

std::unique_ptr<ArchiveTreeNode>
FilterNodeSubtree(const ArchiveTreeNode &_root, std::string_view _query_lower, bool &_has_encrypted_out)
{
    struct Frame {
        const ArchiveTreeNode *src;
        size_t next_child;
        bool self_matches;
        std::vector<std::unique_ptr<ArchiveTreeNode>> matched_children;
    };

    const auto self_matches = [&](const ArchiveTreeNode &_node) noexcept {
        return !_node.full_path.empty() &&
               (ContainsSubstringCI(_node.name, _query_lower) || ContainsSubstringCI(_node.full_path, _query_lower));
    };

    std::vector<Frame> stack;
    stack.push_back({.src = &_root, .next_child = 0, .self_matches = self_matches(_root), .matched_children = {}});

    std::unique_ptr<ArchiveTreeNode> last_result;
    while( !stack.empty() ) {
        Frame &cur = stack.back();
        if( cur.src->is_dir && cur.next_child < cur.src->children.size() ) {
            const ArchiveTreeNode *const child = cur.src->children[cur.next_child++].get();
            if( child )
                stack.push_back(
                    {.src = child, .next_child = 0, .self_matches = self_matches(*child), .matched_children = {}});
            continue;
        }

        const ArchiveTreeNode *const src = cur.src;
        const bool matched = cur.self_matches;
        std::vector<std::unique_ptr<ArchiveTreeNode>> matched_children = std::move(cur.matched_children);
        stack.pop_back();

        std::unique_ptr<ArchiveTreeNode> result;
        if( matched || !matched_children.empty() || src->full_path.empty() ) {
            result = MakeNodeCopyMeta(*src);
            if( result->is_encrypted )
                _has_encrypted_out = true;

            if( matched && src->is_dir && matched_children.empty() ) {
                // Keep a matching directory along with its descendants so users can inspect what matched.
                result->children.reserve(src->children.size());
                for( const auto &child : src->children ) {
                    if( child )
                        result->children.push_back(CloneNodeSubtree(*child, &_has_encrypted_out));
                }
            }
            else {
                result->children = std::move(matched_children);
            }
        }

        if( stack.empty() ) {
            last_result = std::move(result);
        }
        else if( result ) {
            stack.back().matched_children.push_back(std::move(result));
        }
    }
    return last_result;
}

size_t CountPathComponents(const std::string_view _path) noexcept
{
    size_t count = 0;
    size_t pos = 0;
    while( pos < _path.size() ) {
        const size_t slash = _path.find('/', pos);
        const size_t end = (slash == std::string_view::npos) ? _path.size() : slash;
        if( end > pos )
            ++count;
        pos = (slash == std::string_view::npos) ? _path.size() : slash + 1;
    }
    return count;
}

} // namespace archive_tree_detail
} // namespace

ArchiveTree BuildArchiveTree(const std::span<const nc::vfs::ArchiveInspectionEntry> _entries,
                             const ArchiveTreeLimits &_limits)
{
    ArchiveTree tree;
    tree.root = std::make_unique<ArchiveTreeNode>();
    tree.root->is_dir = true;

    // Map full directory path -> pointer to its node. Keys are string_views into each node's
    // immutable heap-allocated full_path, which outlives dir_map.
    ankerl::unordered_dense::map<std::string_view, ArchiveTreeNode *> dir_map;
    const size_t reserve_hint =
        (_limits.max_nodes > 0) ? std::min((_entries.size() / 4) + 4, _limits.max_nodes) : ((_entries.size() / 4) + 4);
    dir_map.reserve(reserve_hint);
    dir_map.emplace(std::string_view{tree.root->full_path}, tree.root.get());

    size_t total_nodes = 0;
    std::string scratch_path;

    auto count_missing_dirs = [&](const std::string_view _dir_path) -> size_t {
        if( _dir_path.empty() || dir_map.contains(_dir_path) )
            return 0;
        scratch_path.clear();
        size_t missing = 0;
        size_t pos = 0;
        while( pos < _dir_path.size() ) {
            const size_t slash = _dir_path.find('/', pos);
            const size_t end = (slash == std::string_view::npos) ? _dir_path.size() : slash;
            const std::string_view comp = _dir_path.substr(pos, end - pos);
            pos = (slash == std::string_view::npos) ? _dir_path.size() : slash + 1;
            if( comp.empty() )
                continue;
            if( !scratch_path.empty() )
                scratch_path.push_back('/');
            scratch_path.append(comp);
            if( !dir_map.contains(std::string_view{scratch_path}) )
                ++missing;
        }
        return missing;
    };

    auto ensure_dir = [&](const std::string_view _dir_path) -> ArchiveTreeNode * {
        if( _dir_path.empty() )
            return tree.root.get();
        if( const auto it = dir_map.find(_dir_path); it != dir_map.end() )
            return it->second;

        ArchiveTreeNode *parent = tree.root.get();
        scratch_path.clear();

        size_t pos = 0;
        while( pos < _dir_path.size() ) {
            const size_t slash = _dir_path.find('/', pos);
            const size_t end = (slash == std::string_view::npos) ? _dir_path.size() : slash;
            const std::string_view comp = _dir_path.substr(pos, end - pos);
            pos = (slash == std::string_view::npos) ? _dir_path.size() : slash + 1;
            if( comp.empty() )
                continue;

            if( !scratch_path.empty() )
                scratch_path.push_back('/');
            scratch_path.append(comp);

            if( const auto it = dir_map.find(std::string_view{scratch_path}); it != dir_map.end() ) {
                parent = it->second;
                continue;
            }

            auto node = std::make_unique<ArchiveTreeNode>();
            node->name = std::string{comp};
            node->full_path = scratch_path;
            node->is_dir = true;
            ArchiveTreeNode *raw = node.get();
            parent->children.push_back(std::move(node));
            dir_map.emplace(std::string_view{raw->full_path}, raw);
            ++total_nodes;
            parent = raw;
        }
        return parent;
    };

    for( const nc::vfs::ArchiveInspectionEntry &entry : _entries ) {
        if( entry.path.empty() )
            continue;
        if( _limits.max_path_bytes > 0 && entry.path.size() > _limits.max_path_bytes ) {
            tree.truncated = true;
            continue;
        }
        const size_t component_count = archive_tree_detail::CountPathComponents(entry.path);
        if( component_count == 0 )
            continue;
        if( _limits.max_depth > 0 && component_count > _limits.max_depth ) {
            tree.truncated = true;
            continue;
        }

        if( entry.is_dir ) {
            const size_t missing_dirs = count_missing_dirs(entry.path);
            if( _limits.max_nodes > 0 && missing_dirs > 0 &&
                (total_nodes >= _limits.max_nodes || missing_dirs > (_limits.max_nodes - total_nodes)) ) {
                tree.truncated = true;
                break;
            }
            ArchiveTreeNode *dir_node = ensure_dir(entry.path);
            if( entry.mtime != 0 && dir_node->mtime == 0 )
                dir_node->mtime = entry.mtime;
            if( entry.is_encrypted ) {
                dir_node->is_encrypted = true;
                tree.has_encrypted_entries = true;
            }
            continue;
        }

        const size_t last_slash = entry.path.rfind('/');
        const std::string_view parent_path =
            (last_slash == std::string::npos) ? std::string_view{} : std::string_view{entry.path}.substr(0, last_slash);
        const std::string_view name = (last_slash == std::string::npos)
                                          ? std::string_view{entry.path}
                                          : std::string_view{entry.path}.substr(last_slash + 1);
        if( name.empty() )
            continue;

        const size_t needed_nodes = count_missing_dirs(parent_path) + 1;
        if( _limits.max_nodes > 0 &&
            (total_nodes >= _limits.max_nodes || needed_nodes > (_limits.max_nodes - total_nodes)) ) {
            tree.truncated = true;
            break;
        }

        ArchiveTreeNode *parent = ensure_dir(parent_path);
        auto node = std::make_unique<ArchiveTreeNode>();
        node->name = std::string{name};
        node->full_path = entry.path;
        node->size = entry.uncompressed_size;
        node->mtime = entry.mtime;
        node->is_dir = false;
        node->is_symlink = entry.is_symlink;
        node->is_encrypted = entry.is_encrypted;
        node->symlink_target = entry.symlink_target;
        if( entry.is_encrypted )
            tree.has_encrypted_entries = true;
        parent->children.push_back(std::move(node));
        ++total_nodes;
    }

    archive_tree_detail::FinalizeTree(*tree.root, /*_sort_children=*/true);
    tree.total_files = tree.root->descendant_files;
    tree.total_dirs = tree.root->descendant_dirs;
    tree.total_uncompressed_size = tree.root->size;
    return tree;
}

std::vector<const ArchiveTreeNode *> ComputeAutoExpandNodes(const ArchiveTree &_tree, const size_t _max_depth)
{
    std::vector<const ArchiveTreeNode *> nodes;
    if( !_tree.root || _max_depth == 0 )
        return nodes;

    const ArchiveTreeNode *cursor = _tree.root.get();
    for( size_t depth = 0; depth < _max_depth; ++depth ) {
        if( cursor->children.size() != 1 || !cursor->children.front()->is_dir )
            break;
        cursor = cursor->children.front().get();
        nodes.push_back(cursor);
    }
    return nodes;
}

std::optional<int> ComputeCompressionSavingsPercent(const uint64_t _compressed, const uint64_t _uncompressed) noexcept
{
    if( _uncompressed == 0 || _compressed >= _uncompressed )
        return std::nullopt;
    const double ratio =
        (static_cast<double>(_uncompressed - _compressed) / static_cast<double>(_uncompressed)) * 100.0;
    const int pct = static_cast<int>(std::llround(ratio));
    return std::clamp(pct, 0, 99);
}

ArchiveTree FilterArchiveTree(const ArchiveTree &_source, const std::string_view _query)
{
    if( !_source.root )
        return ArchiveTree{};

    if( _query.empty() ) {
        ArchiveTree copy;
        copy.root = archive_tree_detail::CloneNodeSubtree(*_source.root);
        copy.total_files = _source.total_files;
        copy.total_dirs = _source.total_dirs;
        copy.total_uncompressed_size = _source.total_uncompressed_size;
        copy.has_encrypted_entries = _source.has_encrypted_entries;
        copy.truncated = _source.truncated;
        return copy;
    }

    const std::string query_lower = archive_tree_detail::ASCIILowerCopy(_query);
    ArchiveTree filtered;
    bool has_encrypted = false;
    filtered.root = archive_tree_detail::FilterNodeSubtree(*_source.root, query_lower, has_encrypted);
    if( !filtered.root ) {
        filtered.root = std::make_unique<ArchiveTreeNode>();
        filtered.root->is_dir = true;
    }
    // Source is already sorted and filtering/cloning preserves child order.
    archive_tree_detail::FinalizeTree(*filtered.root, /*_sort_children=*/false);
    filtered.total_files = filtered.root->descendant_files;
    filtered.total_dirs = filtered.root->descendant_dirs;
    filtered.total_uncompressed_size = filtered.root->size;
    filtered.has_encrypted_entries = has_encrypted;
    filtered.truncated = _source.truncated;
    return filtered;
}

} // namespace nc::viewer
