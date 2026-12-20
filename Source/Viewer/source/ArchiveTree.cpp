// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include <Viewer/ArchiveTree.h>
#include <algorithm>
#include <cmath>
#include <unordered_map>

namespace nc::viewer {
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

void FinalizeNode(ArchiveTreeNode &_node)
{
    if( !_node.is_dir )
        return;

    std::ranges::sort(_node.children,
                      [](const std::unique_ptr<ArchiveTreeNode> &_lhs, const std::unique_ptr<ArchiveTreeNode> &_rhs) {
                          if( _lhs->is_dir != _rhs->is_dir )
                              return _lhs->is_dir;
                          return CompareNamesCI(_lhs->name, _rhs->name) < 0;
                      });

    uint64_t total_size = 0;
    size_t files = 0;
    size_t dirs = 0;
    for( auto &child : _node.children ) {
        FinalizeNode(*child);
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
    _node.size = total_size;
    _node.descendant_files = files;
    _node.descendant_dirs = dirs;
}

std::unique_ptr<ArchiveTreeNode> CloneNodeSubtree(const ArchiveTreeNode &_src)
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
    copy->children.reserve(_src.children.size());
    for( const auto &child : _src.children )
        copy->children.push_back(CloneNodeSubtree(*child));
    return copy;
}

std::unique_ptr<ArchiveTreeNode>
FilterNodeSubtree(const ArchiveTreeNode &_src, std::string_view _query_lower, bool &_has_encrypted_out)
{
    const bool self_matches = !_src.full_path.empty() && (ContainsSubstringCI(_src.name, _query_lower) ||
                                                          ContainsSubstringCI(_src.full_path, _query_lower));

    std::vector<std::unique_ptr<ArchiveTreeNode>> matched_children;
    if( _src.is_dir ) {
        for( const auto &child : _src.children ) {
            if( auto kept = FilterNodeSubtree(*child, _query_lower, _has_encrypted_out) )
                matched_children.push_back(std::move(kept));
        }
    }

    if( !self_matches && matched_children.empty() && !_src.full_path.empty() )
        return nullptr;

    auto copy = std::make_unique<ArchiveTreeNode>();
    copy->name = _src.name;
    copy->full_path = _src.full_path;
    copy->size = _src.size;
    copy->mtime = _src.mtime;
    copy->is_dir = _src.is_dir;
    copy->is_symlink = _src.is_symlink;
    copy->is_encrypted = _src.is_encrypted;
    copy->symlink_target = _src.symlink_target;
    if( copy->is_encrypted )
        _has_encrypted_out = true;

    if( self_matches && _src.is_dir && matched_children.empty() ) {
        // Keep a matching directory along with its descendants so users can inspect what matched.
        copy->children.reserve(_src.children.size());
        for( const auto &child : _src.children ) {
            auto cloned = CloneNodeSubtree(*child);
            if( cloned->is_encrypted )
                _has_encrypted_out = true;
            copy->children.push_back(std::move(cloned));
        }
    }
    else {
        copy->children = std::move(matched_children);
    }

    return copy;
}

} // namespace archive_tree_detail
} // namespace

ArchiveTree BuildArchiveTree(const std::span<const nc::vfs::ArchiveInspectionEntry> _entries)
{
    ArchiveTree tree;
    tree.root = std::make_unique<ArchiveTreeNode>();
    tree.root->is_dir = true;

    // Map full directory path -> pointer to its node (valid because nodes are heap-allocated via unique_ptr).
    std::unordered_map<std::string, ArchiveTreeNode *> dir_map;
    dir_map.reserve((_entries.size() / 4) + 4);
    dir_map.emplace(std::string{}, tree.root.get());

    // Map full entry path -> non-dir node or existing dir node inside its parent for deduping.
    auto ensure_dir = [&](std::string_view _dir_path) -> ArchiveTreeNode * {
        if( _dir_path.empty() )
            return tree.root.get();
        if( const auto it = dir_map.find(std::string{_dir_path}); it != dir_map.end() )
            return it->second;

        ArchiveTreeNode *parent = tree.root.get();
        std::string current_path;
        current_path.reserve(_dir_path.size());

        size_t pos = 0;
        while( pos < _dir_path.size() ) {
            const size_t slash = _dir_path.find('/', pos);
            const size_t end = (slash == std::string_view::npos) ? _dir_path.size() : slash;
            const std::string_view comp = _dir_path.substr(pos, end - pos);
            pos = (slash == std::string_view::npos) ? _dir_path.size() : slash + 1;
            if( comp.empty() )
                continue;

            if( !current_path.empty() )
                current_path.push_back('/');
            current_path.append(comp);

            if( const auto it = dir_map.find(current_path); it != dir_map.end() ) {
                parent = it->second;
                continue;
            }

            auto node = std::make_unique<ArchiveTreeNode>();
            node->name = std::string{comp};
            node->full_path = current_path;
            node->is_dir = true;
            ArchiveTreeNode *raw = node.get();
            parent->children.push_back(std::move(node));
            dir_map.emplace(current_path, raw);
            parent = raw;
        }
        return parent;
    };

    for( const nc::vfs::ArchiveInspectionEntry &entry : _entries ) {
        if( entry.path.empty() )
            continue;

        if( entry.is_encrypted )
            tree.has_encrypted_entries = true;

        if( entry.is_dir ) {
            ArchiveTreeNode *dir_node = ensure_dir(entry.path);
            if( entry.mtime != 0 && dir_node->mtime == 0 )
                dir_node->mtime = entry.mtime;
            if( entry.is_encrypted )
                dir_node->is_encrypted = true;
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
        parent->children.push_back(std::move(node));
    }

    archive_tree_detail::FinalizeNode(*tree.root);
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
    archive_tree_detail::FinalizeNode(*filtered.root);
    filtered.total_files = filtered.root->descendant_files;
    filtered.total_dirs = filtered.root->descendant_dirs;
    filtered.total_uncompressed_size = filtered.root->size;
    filtered.has_encrypted_entries = has_encrypted;
    return filtered;
}

} // namespace nc::viewer
