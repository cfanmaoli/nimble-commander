// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Utility/FileMask.h>
#include <VFS/VFSDeclarations.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <string_view>

namespace nc::core {

// A text search inside the files of a native directory tree, backed by ripgrep core crates
// (nc-ripgrep: ignore + grep-searcher + grep-regex).
// The C++ VFS implementation (SearchForFiles + SearchInFile) stays in charge of archives,
// network hosts and non-UTF-8 encodings; this covers native UTF-8/ASCII literal & regex searches.
class ParallelContentSearch
{
public:
    struct Filter {
        std::string text;
        std::string filename_mask;
        utility::FileMask::Type filename_mask_type = utility::FileMask::Type::Mask;
        bool is_regex = false;
        bool case_sensitive = false;
        bool whole_phrase = false;
        bool not_containing = false;
        bool respect_gitignore = false;
        bool skip_binary = true;
        bool enforce_min_file_size = false;
        uint64_t min_file_size = 0;
        bool enforce_max_file_size = false;
        // Files bigger than this are skipped; 0 means no limit unless enforce_max_file_size is true.
        uint64_t max_file_size = 0;
        bool go_into_subdirs = true;
    };

    struct Hit {
        std::string name;     // file name without the directory
        std::string dir_path; // absolute directory, with a trailing slash
        uint64_t offset = 0;  // first match byte offset within the file
        uint64_t bytes_len = 0;
        uint64_t line_number = 0; // 1-based line number of first match (0 for not_containing)
        uint64_t match_count = 0;
        bool match_count_capped = false;
        std::string snippet; // single-line UTF-8 excerpt around first match
        size_t snippet_match_offset = 0;
        size_t snippet_match_len = 0;
        bool has_stat = false;
        vfs::Stat st;
    };

    using FoundCallback = std::function<void(const Hit &)>;
    // Reports every directory the walk enters, for the "looking in" label.
    using LookInCallback = std::function<void(const std::string &)>;

    // Validates a regex pattern with the ripgrep engine. Returns std::nullopt if valid,
    // or a human-readable error message if invalid.
    [[nodiscard]] static std::optional<std::string>
    ValidateRegex(std::string_view _pattern, bool _case_sensitive, bool _whole_phrase);

    ParallelContentSearch();
    ~ParallelContentSearch();
    ParallelContentSearch(const ParallelContentSearch &) = delete;
    ParallelContentSearch &operator=(const ParallelContentSearch &) = delete;

    bool Go(const std::string &_root,
            const Filter &_filter,
            FoundCallback _found,
            std::function<void()> _finish,
            LookInCallback _looking_in = nullptr);

    void Stop();
    void Wait();

    [[nodiscard]] bool IsRunning() const;
    [[nodiscard]] uint64_t FilesScanned() const;
    [[nodiscard]] uint64_t FilesSkipped() const;
    [[nodiscard]] uint64_t Matches() const;

    // opaque state; public only so that the translation unit's helpers can name it
    struct Impl;

private:
    std::unique_ptr<Impl> m_Impl;
};

} // namespace nc::core
