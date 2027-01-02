// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "../Job.h"
#include "CompressionOptions.h"
#include <VFS/VFS.h>
#include <Base/chained_strings.h>

struct archive;
struct archive_entry;

namespace nc::ops {

struct CompressionJobCallbacks {
    std::function<void()> m_TargetPathDefined = [] {};

    enum class SourceScanErrorResolution : uint8_t {
        Stop,
        Skip,
        Retry
    };
    std::function<SourceScanErrorResolution(Error _err, const std::string &_path, VFSHost &_vfs)> m_SourceScanError =
        [](Error, const std::string &, VFSHost &) { return SourceScanErrorResolution::Stop; };

    enum class SourceAccessErrorResolution : uint8_t {
        Stop,
        Skip,
        Retry
    };
    std::function<SourceAccessErrorResolution(Error _err, const std::string &_path, VFSHost &_vfs)>
        m_SourceAccessError = [](Error, const std::string &, VFSHost &) { return SourceAccessErrorResolution::Stop; };

    enum class SourceReadErrorResolution : uint8_t {
        Stop,
        Skip
    };
    std::function<SourceReadErrorResolution(Error _err, const std::string &_path, VFSHost &_vfs)> m_SourceReadError =
        [](Error, const std::string &, VFSHost &) { return SourceReadErrorResolution::Stop; };

    std::function<void(Error _err, const std::string &_path, VFSHost &_vfs)> m_TargetWriteError =
        [](Error, const std::string &, VFSHost &) {};
};

class CompressionJob final : public Job, public CompressionJobCallbacks
{
public:
    CompressionJob(std::vector<VFSListingItem> _src_files,
                   std::string _dst_root,
                   VFSHostPtr _dst_vfs,
                   std::string _password,
                   CompressionOptions _options = {});
    ~CompressionJob() override;

    const std::string &TargetArchivePath() const;

private:
    struct Source;
    enum class StepResult : uint8_t {
        Stopped,
        Done,
        Skipped
    };

    void Perform() override;
    std::optional<Source> ScanItems();
    bool ScanItem(const VFSListingItem &_item, Source &_ctx, std::vector<char> &_bulk_scratch);
    bool ScanItem(const std::string &_full_path,
                  const std::string &_filename,
                  unsigned _vfs_no,
                  unsigned _basepath_no,
                  const base::chained_strings::node *_prefix,
                  Source &_ctx,
                  std::vector<char> &_bulk_scratch);
    bool ScanDirectoryContents(const std::string &_dir_path,
                               unsigned _vfs_no,
                               unsigned _basepath_no,
                               const base::chained_strings::node *_dir_node,
                               Source &_ctx,
                               std::vector<char> &_bulk_scratch);
    bool BuildArchive(const std::string &_proposed_arcname);
    bool CanUseParallelZipWriter() const noexcept;
    bool BuildParallelZipArchive();
    void ProcessItems();
    void ProcessItem(const base::chained_strings::node &_node, int _index);
    StepResult ProcessDirectoryItem(int _index, const std::string &_relative_path, const std::string &_full_path);
    StepResult ProcessRegularItem(int _index, const std::string &_relative_path, const std::string &_full_path);
    StepResult ProcessSymlinkItem(int _index, const std::string &_relative_path, const std::string &_full_path);

    std::string FindSuitableFilename(const std::string &_proposed_arcname) const;
    bool IsEncrypted() const noexcept;
    struct ::archive_entry *PrepareArchiveEntry();

    static ssize_t WriteCallback(struct archive *_archive, void *_client_data, const void *_buffer, size_t _length);
    static int CloseCallback(struct archive *_archive, void *_client_data);

    ssize_t WriteCallback(struct archive *_archive, const void *_buffer, size_t _length);
    bool FlushWriteBuffer();

    bool WriteEAs(struct ::archive *_a, std::span<const std::byte> _md, std::string_view _path, std::string_view _name);
    bool WriteEAsIfAny(VFSFile &_src, struct ::archive *_a, std::string_view _source_fn);
    static void archive_entry_copy_stat(struct ::archive_entry *_ae, const VFSStat &_vfs_stat);

    std::vector<VFSListingItem> m_InitialListingItems;
    std::string m_DstRoot;
    VFSHostPtr m_DstVFS;
    std::string m_TargetArchivePath;
    std::string m_Password;
    CompressionOptions m_Options;

    struct ::archive *m_Archive = nullptr;
    struct ::archive_entry *m_ArchiveEntry = nullptr;
    std::shared_ptr<VFSFile> m_TargetFile;
    static constexpr size_t m_WriteBufferCapacity = size_t{1024} * 1024;
    static constexpr size_t m_ReadBufferCapacity = size_t{1024} * 1024;
    std::vector<std::byte> m_WriteBuffer;
    std::unique_ptr<char[]> m_ReadBuffer;
    // True only after the target was created by this job with OF_NoExist - cleanup must never
    // unlink a file that appeared under the chosen name from somewhere else.
    bool m_TargetCreated = false;
    bool m_TargetCommitted = false;
    std::optional<Error> m_TargetFileLastError;

    std::unique_ptr<const Source> m_Source;
};

} // namespace nc::ops
