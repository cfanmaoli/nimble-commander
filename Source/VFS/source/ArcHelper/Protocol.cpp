// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Protocol.h"
#include <yyjson.h>
#include <algorithm>
#include <limits>
#include <memory>

namespace nc::vfs::rar {

bool Entry::IsLink() const noexcept
{
    return link_type != LinkType::Regular;
}

namespace {

struct YYDocDeleter {
    void operator()(yyjson_doc *_doc) const noexcept { yyjson_doc_free(_doc); }
};
using YYDocPtr = std::unique_ptr<yyjson_doc, YYDocDeleter>;

YYDocPtr ParseObject(const std::string_view _json)
{
    YYDocPtr doc{yyjson_read(_json.data(), _json.size(), YYJSON_READ_NOFLAG)};
    if( !doc || !yyjson_is_obj(yyjson_doc_get_root(doc.get())) )
        return nullptr;
    return doc;
}

std::optional<uint64_t> ReadUint(yyjson_val *_obj, const char *_name)
{
    yyjson_val *const val = yyjson_obj_get(_obj, _name);
    if( val == nullptr )
        return std::nullopt;
    if( yyjson_is_uint(val) )
        return yyjson_get_uint(val);
    if( yyjson_is_sint(val) && yyjson_get_sint(val) >= 0 )
        return static_cast<uint64_t>(yyjson_get_sint(val));
    return std::nullopt;
}

std::optional<int64_t> ReadInt(yyjson_val *_obj, const char *_name)
{
    yyjson_val *const val = yyjson_obj_get(_obj, _name);
    if( val == nullptr )
        return std::nullopt;
    if( yyjson_is_sint(val) )
        return yyjson_get_sint(val);
    if( yyjson_is_uint(val) && yyjson_get_uint(val) <= static_cast<uint64_t>(std::numeric_limits<int64_t>::max()) )
        return static_cast<int64_t>(yyjson_get_uint(val));
    return std::nullopt;
}

std::optional<bool> ReadBool(yyjson_val *_obj, const char *_name)
{
    yyjson_val *const val = yyjson_obj_get(_obj, _name);
    if( val == nullptr || !yyjson_is_bool(val) )
        return std::nullopt;
    return yyjson_get_bool(val);
}

std::optional<std::string_view> ReadString(yyjson_val *_obj, const char *_name)
{
    yyjson_val *const val = yyjson_obj_get(_obj, _name);
    if( val == nullptr || !yyjson_is_str(val) )
        return std::nullopt;
    return std::string_view{yyjson_get_str(val), yyjson_get_len(val)};
}

// The helper reports '/'-separated paths, but some archives carry Windows-style separators.
std::string NormalizeName(std::string_view _name)
{
    std::string name{_name};
    std::ranges::replace(name, '\\', '/');
    return name;
}

std::vector<std::string> SplitComponents(std::string_view _name)
{
    std::vector<std::string> components;
    size_t pos = 0;
    while( pos <= _name.size() ) {
        const size_t slash = _name.find('/', pos);
        const size_t end = slash == std::string_view::npos ? _name.size() : slash;
        if( end > pos )
            components.emplace_back(_name.substr(pos, end - pos));
        if( slash == std::string_view::npos )
            break;
        pos = slash + 1;
    }
    return components;
}

std::optional<Entry>
ParseEntry(yyjson_val *_obj, const size_t _max_raw_name_bytes, const bool _split_components, bool &_oversized_name)
{
    _oversized_name = false;
    const std::optional<uint64_t> index = ReadUint(_obj, "index");
    if( !index || *index > std::numeric_limits<uint32_t>::max() )
        return std::nullopt;

    const std::optional<std::string_view> name = ReadString(_obj, "name");
    if( !name || name->empty() )
        return std::nullopt;

    if( _max_raw_name_bytes > 0 && name->size() > _max_raw_name_bytes ) {
        _oversized_name = true;
        return std::nullopt;
    }

    Entry entry;
    entry.index = static_cast<uint32_t>(*index);
    entry.name = NormalizeName(*name);
    if( _split_components )
        entry.components = SplitComponents(entry.name);
    entry.dir = ReadBool(_obj, "dir").value_or(false);
    entry.encrypted = ReadBool(_obj, "encrypted").value_or(false);
    entry.solid = ReadBool(_obj, "solid").value_or(false);
    entry.size = ReadUint(_obj, "size").value_or(0);
    entry.packed = ReadUint(_obj, "packed").value_or(0);
    entry.mtime = static_cast<time_t>(ReadInt(_obj, "mtime").value_or(0));
    entry.crc = static_cast<uint32_t>(ReadUint(_obj, "crc").value_or(0));

    const int64_t link_type = ReadInt(_obj, "link_type").value_or(0);
    if( link_type >= static_cast<int64_t>(LinkType::Regular) && link_type <= static_cast<int64_t>(LinkType::FileCopy) )
        entry.link_type = static_cast<LinkType>(link_type);

    // An empty target means that the helper couldn't provide one - treat it as unknown.
    if( const std::optional<std::string_view> target = ReadString(_obj, "link_target"); target && !target->empty() )
        entry.link_target = std::string{*target};

    // The helper reports the Unix mode only when the archive carries one; a zero isn't a mode.
    if( const std::optional<uint64_t> mode = ReadUint(_obj, "mode");
        mode && *mode != 0 && *mode <= std::numeric_limits<mode_t>::max() )
        entry.mode = static_cast<mode_t>(*mode);

    return entry;
}

} // namespace

ParsedListingLine
ParseListingLine(const std::string_view _line, const size_t _max_raw_name_bytes, const bool _split_components)
{
    if( _line.empty() || _line == "\r" )
        return ParsedListingLine{.status = ListingLineStatus::Empty};

    const YYDocPtr doc = ParseObject(_line);
    if( !doc )
        return ParsedListingLine{.status = ListingLineStatus::Invalid};
    yyjson_val *const root = yyjson_doc_get_root(doc.get());

    if( const std::optional<bool> done = ReadBool(root, "done"); done && *done ) {
        return ParsedListingLine{
            .status = ListingLineStatus::Done,
            .reported_entries = ReadUint(root, "entries").value_or(0),
        };
    }

    bool oversized_name = false;
    std::optional<Entry> entry = ParseEntry(root, _max_raw_name_bytes, _split_components, oversized_name);
    if( oversized_name )
        return ParsedListingLine{.status = ListingLineStatus::OversizedName};
    if( !entry )
        return ParsedListingLine{.status = ListingLineStatus::Invalid};
    return ParsedListingLine{
        .status = ListingLineStatus::Entry,
        .entry = std::move(*entry),
    };
}

std::optional<Listing> ParseListing(const std::string_view _json_lines)
{
    Listing listing;
    size_t pos = 0;
    while( pos < _json_lines.size() ) {
        const size_t eol = _json_lines.find('\n', pos);
        const size_t line_end = eol == std::string_view::npos ? _json_lines.size() : eol;
        const std::string_view line = _json_lines.substr(pos, line_end - pos);
        pos = eol == std::string_view::npos ? _json_lines.size() : eol + 1;

        ParsedListingLine parsed = ParseListingLine(line);
        switch( parsed.status ) {
            case ListingLineStatus::Empty:
                continue;
            case ListingLineStatus::Done:
                listing.done = true;
                listing.reported_entries = parsed.reported_entries;
                continue;
            case ListingLineStatus::Entry:
                listing.entries.emplace_back(std::move(*parsed.entry));
                continue;
            case ListingLineStatus::OversizedName:
            case ListingLineStatus::Invalid:
                return std::nullopt;
        }
    }

    return listing;
}

std::optional<std::string> ParseLinkResponse(const std::string_view _json)
{
    const YYDocPtr doc = ParseObject(_json);
    if( !doc )
        return std::nullopt;
    yyjson_val *const root = yyjson_doc_get_root(doc.get());

    if( const std::optional<bool> ok = ReadBool(root, "ok"); ok && !*ok )
        return std::nullopt;

    const std::optional<std::string_view> target = ReadString(root, "target");
    if( !target || target->empty() )
        return std::nullopt;
    return std::string{*target};
}

std::optional<HelperVersion> ParseVersionResponse(const std::string_view _json)
{
    const YYDocPtr doc = ParseObject(_json);
    if( !doc )
        return std::nullopt;
    yyjson_val *const root = yyjson_doc_get_root(doc.get());

    const std::optional<uint64_t> protocol = ReadUint(root, "protocol");
    if( !protocol || *protocol > std::numeric_limits<int>::max() )
        return std::nullopt;

    HelperVersion version;
    version.protocol = static_cast<int>(*protocol);
    if( const std::optional<uint64_t> unrar = ReadUint(root, "unrar");
        unrar && *unrar <= static_cast<uint64_t>(std::numeric_limits<int>::max()) )
        version.unrar = static_cast<int>(*unrar);
    return version;
}

} // namespace nc::vfs::rar
