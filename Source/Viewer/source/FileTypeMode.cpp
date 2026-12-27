// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
// File-type classification inspired by Das Commander (e-kotov/das-commander).
#include <Viewer/FileTypeMode.h>
#include <Utility/PathManip.h>
#include <Utility/UTIImpl.h>
#include <algorithm>
#include <array>
#include <string>

namespace nc::viewer {
namespace {

std::string ASCIILowercase(std::string_view _value)
{
    std::string result{_value};
    std::ranges::transform(result, result.begin(), [](char _ch) {
        return (_ch >= 'A' && _ch <= 'Z') ? static_cast<char>(_ch - 'A' + 'a') : _ch;
    });
    return result;
}

bool IsKnownTextFilename(std::string_view _lowercase_name) noexcept
{
    static constexpr std::array<std::string_view, 21> names{
        ".bashrc",     ".editorconfig", ".env",           ".gitattributes", ".gitignore", ".profile",   ".zshrc",
        "brewfile",    "changelog",     "cmakelists.txt", "containerfile",  "copying",    "dockerfile", "gemfile",
        "gnumakefile", "license",       "makefile",       "podfile",        "procfile",   "rakefile",   "readme",
    };
    static_assert(std::ranges::is_sorted(names));
    return std::ranges::binary_search(names, _lowercase_name);
}

std::string FileTypeExtension(std::string_view _path)
{
    const auto name = utility::PathManip::Filename(_path);
    // A lone leading dot marks a hidden dotfile (e.g. ".zshrc"), not an extension.
    if( name.starts_with('.') && name.find('.', 1) == std::string_view::npos )
        return {};
    return ASCIILowercase(utility::PathManip::Extension(name));
}

bool IsKnownTableExtension(std::string_view _ext) noexcept
{
    static constexpr std::array<std::string_view, 3> exts{"csv", "tab", "tsv"};
    static_assert(std::ranges::is_sorted(exts));
    return std::ranges::binary_search(exts, _ext);
}

bool IsKnownTextExtension(std::string_view _ext) noexcept
{
    // Sorted for binary_search. Includes extensions like "ts"/"mts"/"cts" whose macOS UTI
    // can resolve to public.mpeg-2-transport-stream (audiovisual-content).
    static constexpr std::array<std::string_view, 60> exts{
        "bash",       "c",   "cc",  "cfg", "cjs",      "cmake",     "conf", "cpp",  "css",  "cts",  "cxx", "diff",
        "dockerfile", "go",  "h",   "hh",  "hpp",      "htm",       "html", "hxx",  "ini",  "java", "js",  "json",
        "jsonc",      "jsx", "log", "lua", "m",        "markdown",  "md",   "mjs",  "mk",   "mm",   "mts", "patch",
        "plist",      "py",  "pyi", "pyw", "qmd",      "r",         "rs",   "rst",  "scss", "sh",   "sql", "swift",
        "toml",       "ts",  "tsx", "txt", "xcconfig", "xcstrings", "xml",  "yaml", "yml",  "zig",  "zon", "zsh",
    };
    static_assert(std::ranges::is_sorted(exts));
    return std::ranges::binary_search(exts, _ext);
}

bool IsKnownPDFOrImageExtension(std::string_view _ext) noexcept
{
    static constexpr std::array<std::string_view, 23> exts{
        "arw", "avif", "bmp", "cr2", "cr3", "dng", "gif", "heic", "heif", "icns", "ico",  "jpeg",
        "jpg", "jxl",  "nef", "pdf", "png", "psd", "raw", "svg",  "tif",  "tiff", "webp",
    };
    static_assert(std::ranges::is_sorted(exts));
    return std::ranges::binary_search(exts, _ext);
}

bool IsKnownDocumentOrMediaExtension(std::string_view _ext) noexcept
{
    static constexpr std::array<std::string_view, 29> docs{
        "aac", "aiff", "avi", "doc",  "docx",    "epub",       "flac", "key", "m4a",  "m4v",
        "mkv", "mov",  "mp3", "mp4",  "numbers", "odp",        "ods",  "odt", "ogg",  "pages",
        "ppt", "pptx", "rtf", "rtfd", "wav",     "webarchive", "webm", "xls", "xlsx",
    };
    static_assert(std::ranges::is_sorted(docs));
    return std::ranges::binary_search(docs, _ext);
}

bool IsKnownArchiveExtension(std::string_view _ext) noexcept
{
    static constexpr std::array<std::string_view, 38> exts{
        "7z",   "apk", "ar",  "bz2", "bzip2", "cab",  "cpgz", "cpio",  "deb", "ear", "gz",  "gzip", "ipa",
        "iso",  "jar", "lha", "lz",  "lz4",   "lzma", "lzo",  "mtree", "pax", "rar", "rpm", "tar",  "tbz",
        "tbz2", "tgz", "tlz", "txz", "tzst",  "war",  "whl",  "xar",   "xz",  "z",   "zip", "zst",
    };
    static_assert(std::ranges::is_sorted(exts));
    return std::ranges::binary_search(exts, _ext);
}

bool MatchesQuickLookPreferredExtensions(std::string_view _lower_ext, std::string_view _list) noexcept
{
    auto is_delim = [](char _ch) noexcept {
        return _ch == ',' || _ch == ';' || _ch == ' ' || _ch == '\t' || _ch == '\r' || _ch == '\n';
    };
    auto to_lower = [](char _ch) noexcept {
        return (_ch >= 'A' && _ch <= 'Z') ? static_cast<char>(_ch - 'A' + 'a') : _ch;
    };

    size_t pos = 0;
    while( pos < _list.size() ) {
        while( pos < _list.size() && is_delim(_list[pos]) )
            ++pos;
        if( pos >= _list.size() )
            break;
        const size_t start = pos;
        while( pos < _list.size() && !is_delim(_list[pos]) )
            ++pos;
        std::string_view token = _list.substr(start, pos - start);
        while( !token.empty() && token.front() == '.' )
            token.remove_prefix(1);
        if( token.empty() )
            continue;
        if( token == "*" )
            return true;
        if( token.size() != _lower_ext.size() )
            continue;
        bool match = true;
        for( size_t i = 0; i < token.size(); ++i ) {
            if( to_lower(token[i]) != _lower_ext[i] ) {
                match = false;
                break;
            }
        }
        if( match )
            return true;
    }
    return false;
}

ViewMode NormalizeArchiveDefaultMode(ViewMode _mode) noexcept
{
    switch( _mode ) {
        case ViewMode::Archive:
        case ViewMode::Hex:
        case ViewMode::Preview:
            return _mode;
        default:
            return ViewMode::Archive;
    }
}

} // namespace

FileTypeGroup ClassifyViewerFileType(std::string_view _path, bool _has_syntax_highlighting) noexcept
{
    try {
        const auto filename = utility::PathManip::Filename(_path);
        const auto lower_name = ASCIILowercase(filename);
        const auto extension = FileTypeExtension(_path);

        if( extension.empty() ) {
            if( _has_syntax_highlighting || IsKnownTextFilename(lower_name) )
                return FileTypeGroup::Text;
            return FileTypeGroup::Other;
        }

        if( IsKnownPDFOrImageExtension(extension) )
            return FileTypeGroup::PDFAndImage;

        if( IsKnownDocumentOrMediaExtension(extension) )
            return FileTypeGroup::DocumentAndMedia;

        if( IsKnownArchiveExtension(extension) )
            return FileTypeGroup::Archive;

        if( IsKnownTableExtension(extension) )
            return FileTypeGroup::Table;

        if( _has_syntax_highlighting || IsKnownTextExtension(extension) )
            return FileTypeGroup::Text;

        [[clang::no_destroy]] static utility::UTIDBImpl types;
        const auto uti = types.UTIForExtension(extension);
        const auto conforms = [&](std::string_view _id) { return uti == _id || types.ConformsTo(uti, _id); };

        if( conforms("public.image") )
            return FileTypeGroup::PDFAndImage;
        if( conforms("public.audiovisual-content") )
            return FileTypeGroup::DocumentAndMedia;
        if( conforms("public.text") || conforms("public.source-code") )
            return FileTypeGroup::Text;
        return FileTypeGroup::Other;
    } catch( ... ) {
        return FileTypeGroup::Other;
    }
}

std::optional<ViewMode> DefaultModeForFileType(std::string_view _path,
                                               bool _has_syntax_highlighting,
                                               const FileTypeModeOptions &_options) noexcept
{
    if( !_options.quicklook_preferred_extensions.empty() ) {
        try {
            const auto extension = FileTypeExtension(_path);
            if( MatchesQuickLookPreferredExtensions(extension, _options.quicklook_preferred_extensions) )
                return ViewMode::Preview;
        } catch( ... ) {
            // Fall through to standard classification on allocation failure.
        }
    }

    switch( ClassifyViewerFileType(_path, _has_syntax_highlighting) ) {
        case FileTypeGroup::Text:
            return ViewMode::Text;
        case FileTypeGroup::Table:
            return ViewMode::Table;
        case FileTypeGroup::PDFAndImage:
        case FileTypeGroup::DocumentAndMedia:
            return ViewMode::Preview;
        case FileTypeGroup::Archive:
            return NormalizeArchiveDefaultMode(_options.archive_default_mode);
        case FileTypeGroup::Other:
            return std::nullopt;
    }
    return std::nullopt;
}

} // namespace nc::viewer
