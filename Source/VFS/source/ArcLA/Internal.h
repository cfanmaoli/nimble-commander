// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Base/UnorderedUtil.h>
#include <VFS/VFSFile.h>
#include <ankerl/unordered_dense.h>
#include <deque>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>

namespace nc::vfs::arc {

constexpr inline uint32_t SyntheticArUID = std::numeric_limits<uint32_t>::max();

struct Mediator {
    std::shared_ptr<VFSFile> file;
    enum {
        bufsz = 65536 * 4
    };
    char buf[bufsz];

    static ssize_t myread(struct ::archive *a, void *client_data, const void **buff);
    static off_t myseek(struct ::archive *a, void *client_data, off_t offset, int whence);

    void setup(struct archive *a);
};

struct State {
    // passes ownership of _arc
    State(const VFSFilePtr &_file, struct archive *_arc);
    State(const State &) = delete;
    ~State();

    struct ::archive *Archive() { return m_Archive; }
    struct ::archive_entry *Entry() { return m_Entry; }
    uint32_t UID() { return m_UID; }
    [[nodiscard]] uint64_t Generation() const noexcept { return m_Generation; }
    void SetGeneration(uint64_t _generation) noexcept { m_Generation = _generation; }
    bool Consumed() { return m_Consumed; }

    // assumes that this call is in  archive_read_next_header cycle. sets consumed flag to false
    void SetEntry(struct ::archive_entry *_e, uint32_t _uid);
    void ConsumeEntry() { m_Consumed = true; }

    // libarchive API wrapping
    // any error codes are raw libarchive one, not converted to VFSError
    int Open();
    int Errno();

private:
    void Setup();
    static ssize_t myread(struct ::archive *a, void *client_data, const void **buff);
    static off_t myseek(struct ::archive *a, void *client_data, off_t offset, int whence);

    enum {
        BufferSize = 65536 * 4
    };
    VFSFilePtr m_File;
    struct ::archive *m_Archive = nullptr;
    struct ::archive_entry *m_Entry = nullptr; // entry for current archive state
    uint32_t m_UID = 0;
    uint64_t m_Generation = 0;
    bool m_Consumed = false;
    char m_Buf[BufferSize];
};

struct DirEntry {
    std::string name;
    struct stat st;
    uint32_t aruid = 0; // unique number inside archive in same order as appearance in archive
};

struct Dir {
    std::string full_path;      // should always be with a trailing slash
    std::string name_in_parent; // can be "" only for root directory, full_path will be "/"
    uint64_t content_size = 0;
    bool path_free_of_symlinks = false; // true iff no ancestor dir component is a symlink
    std::vector<DirEntry> entries;
    ankerl::unordered_dense::map<std::string, uint32_t, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>
        name_to_index;
};

struct ZipFastEntry {
    uint64_t local_header_offset = 0;
    uint64_t cd_offset = 0;
    uint64_t comp_size = 0;
    uint64_t uncomp_size = 0;
    uint32_t crc32 = 0;
    uint16_t method = 0; // 0 = STORE, 8 = DEFLATE
    uint16_t gp_flags = 0;
};

struct TarFastEntry {
    uint64_t data_offset = 0;
    uint64_t size = 0;
};

} // namespace nc::vfs::arc
