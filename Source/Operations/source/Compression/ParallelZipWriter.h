// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include "CompressionOptions.h"
#include <VFS/VFS.h>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <ctime>
#include <deque>
#include <expected>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <thread>
#include <unordered_map>
#include <vector>

namespace nc::ops {

// Multi-core streaming ZIP writer supporting unencrypted STORE (0), DEFLATE (8), and ZSTD (93).
// - Small/medium files (<= 8 MiB): compressed concurrently across a reusable worker pool using
//   libdeflate (DEFLATE) or per-worker ZSTD_CCtx (ZSTD), with automatic fallback to STORE when
//   incompressible or matching a known already-compressed extension. Written in strict FIFO order.
// - Large files (> 8 MiB): streamed in bounded RAM using Data Descriptors (and ZIP64 when needed):
//   * DEFLATE: pigz-style parallel DEFLATE (1 MiB blocks with 32 KiB sliding-window overlap and
//     crc32_combine), producing a 100% standard RFC 1951 single DEFLATE stream.
//   * ZSTD: single-frame multi-threaded ZSTDMT with RAII cleanup.
//   * STORE / Auto-STORE: buffered 1 MiB streaming with hardware CRC32.
class ParallelZipWriter
{
public:
    using CancelCheck = std::function<bool()>;
    using BytesProcessedCallback = std::function<void(uint64_t)>;
    using ChunkReader = std::function<std::expected<size_t, Error>(uint8_t *_dst, size_t _max_len)>;

    struct EntryMetadata {
        std::string zip_path;
        mode_t mode = S_IFREG | 0644;
        time_t mtime = 0;
        bool is_dir = false;
        bool is_symlink = false;
    };

    // Threshold above which regular files use bounded-RAM streaming compression.
    static constexpr uint64_t kInMemoryThreshold = 8ULL * 1024ULL * 1024ULL;
    // Block size for pigz-style parallel DEFLATE (1 MiB) and sliding dictionary size (32 KiB).
    static constexpr size_t kParallelDeflateBlockSize = size_t{1024} * 1024;
    static constexpr size_t kDeflateDictSize = 32768;

    // Returns true if _path has a known already-compressed extension (JPEG, PNG, MP4, ZIP, etc.)
    // where re-compressing with DEFLATE or Zstd wastes CPU for negligible size reduction.
    [[nodiscard]] static bool ShouldAutoStore(std::string_view _path) noexcept;

    // Maps user-facing level 1..9 to libdeflate (1..12) or native Zstd (1..16) level.
    [[nodiscard]] static int LibdeflateLevel(int _user_level) noexcept;
    [[nodiscard]] static int NativeZstdLevel(int _user_level) noexcept;

    ParallelZipWriter(VFSFile &_target_file,
                      CompressionMethod _method,
                      int _level,
                      unsigned _worker_count,
                      CancelCheck _cancel_check,
                      BytesProcessedCallback _on_bytes_processed = {});
    ~ParallelZipWriter();

    ParallelZipWriter(const ParallelZipWriter &) = delete;
    ParallelZipWriter &operator=(const ParallelZipWriter &) = delete;

    // Test hook: lowers the threshold at which ZIP64 headers/Data Descriptors/EOCD are emitted so
    // unit tests can exercise real ZIP64 paths without creating multi-GiB files.
    void SetZip64ThresholdForTesting(uint64_t _threshold) noexcept;

    // Enqueues a directory, symlink, AppleDouble xattr entry, or <= 8 MiB regular file.
    [[nodiscard]] std::expected<void, Error> AddInMemoryEntry(EntryMetadata _meta,
                                                              std::vector<uint8_t> _payload,
                                                              bool _allow_compress = true,
                                                              bool _report_bytes = false);

    // Streams a large regular file (> 8 MiB) in bounded RAM. Drains all prior queued entries first.
    // _exact_size should be set only when the caller guarantees _read_chunk will yield exactly that
    // many bytes (e.g. native fstat with shrink guard); non-native VFS callers pass std::nullopt.
    [[nodiscard]] std::expected<void, Error> AddStreamedFile(EntryMetadata _meta,
                                                             uint64_t _estimated_size,
                                                             std::optional<uint64_t> _exact_size,
                                                             const ChunkReader &_read_chunk);

    // Drains workers and writer, writes Central Directory + ZIP64/EOCD, and flushes output buffer.
    // Caller remains responsible for closing _target_file.
    [[nodiscard]] std::expected<void, Error> Finish();

    // Immediately stops worker/writer threads without writing Central Directory or EOCD.
    void Abort() noexcept;

private:
    struct BufferedOutput;
    struct WorkerCompressors;

    struct CDRecord {
        uint16_t version_made_by = 0;
        uint16_t version_needed = 20;
        uint16_t gp_flags = 0x0800u;
        uint16_t method = 0u;
        uint16_t dos_time = 0;
        uint16_t dos_date = 0;
        uint32_t crc32 = 0;
        uint64_t comp_size = 0;
        uint64_t uncomp_size = 0;
        uint32_t external_attr = 0;
        uint64_t local_header_offset = 0;
        bool force_zip64_sizes = false;
        std::string filename;
        std::vector<uint8_t> base_extra;
    };

    struct FileTask {
        uint64_t seq = 0;
        EntryMetadata meta;
        std::vector<uint8_t> payload;
        bool allow_compress = true;
        bool report_bytes = false;
        size_t reserved_bytes = 0;
    };

    struct CompletedFile {
        uint64_t seq = 0;
        EntryMetadata meta;
        uint16_t method = 0u;
        uint32_t crc32 = 0;
        uint64_t uncomp_size = 0;
        std::vector<uint8_t> comp_payload;
        bool report_bytes = false;
        size_t reserved_bytes = 0;
        std::optional<Error> error;
    };

    struct DeflateBlockTask {
        uint64_t block_index = 0;
        std::vector<uint8_t> dict;
        std::vector<uint8_t> data;
        bool is_last = false;
    };

    struct DeflateBlockResult {
        uint64_t block_index = 0;
        uint32_t crc32 = 0;
        size_t uncomp_size = 0;
        std::vector<uint8_t> compressed;
        std::optional<Error> error;
    };

    void StartThreads();
    void JoinThreads() noexcept;
    void WorkerLoop();
    void WriterLoop();
    void SetFatalError(Error _err);
    [[nodiscard]] std::optional<Error> CheckAbortOrError();
    [[nodiscard]] std::expected<void, Error> DrainPipeline();

    [[nodiscard]] CompletedFile CompressInMemoryTask(FileTask &&_task, WorkerCompressors &_comp) const;
    [[nodiscard]] std::expected<void, Error> WriteCompletedFile(const CompletedFile &_item);
    [[nodiscard]] std::expected<void, Error> WriteLocalFileHeader(uint16_t _version_needed,
                                                                  uint16_t _gp_flags,
                                                                  uint16_t _method,
                                                                  uint16_t _dos_time,
                                                                  uint16_t _dos_date,
                                                                  uint32_t _crc32,
                                                                  uint64_t _comp_size,
                                                                  uint64_t _uncomp_size,
                                                                  bool _zip64_dd,
                                                                  std::string_view _filename,
                                                                  const std::vector<uint8_t> &_base_extra);

    [[nodiscard]] std::expected<void, Error>
    StreamStore(const EntryMetadata &_meta, bool _zip64_dd, const ChunkReader &_read_chunk);
    [[nodiscard]] std::expected<void, Error>
    StreamParallelDeflate(const EntryMetadata &_meta, bool _zip64_dd, const ChunkReader &_read_chunk);
    [[nodiscard]] std::expected<void, Error>
    StreamSerialDeflate(const EntryMetadata &_meta, bool _zip64_dd, const ChunkReader &_read_chunk);
    [[nodiscard]] std::expected<void, Error> StreamZstd(const EntryMetadata &_meta,
                                                        bool _zip64_dd,
                                                        std::optional<uint64_t> _exact_size,
                                                        const ChunkReader &_read_chunk);

    CompressionMethod m_Method;
    int m_Level;
    unsigned m_WorkerCount;
    CancelCheck m_CancelCheck;
    BytesProcessedCallback m_OnBytesProcessed;
    uint64_t m_Zip64Limit = 0xFFFFFFFFULL;

    std::unique_ptr<BufferedOutput> m_Out;
    std::vector<CDRecord> m_CDRecords;
    std::vector<uint8_t> m_ExtraScratch;
    std::vector<uint8_t> m_HdrScratch;
    std::unique_ptr<WorkerCompressors> m_InlineCompressors;

    // Shared pipeline state (used when m_WorkerCount >= 2).
    static constexpr size_t kMaxInflightBytes = size_t{64} * 1024 * 1024;
    static constexpr size_t kMaxInflightItems = 256;

    std::mutex m_Mutex;
    std::condition_variable m_WorkCV;
    std::condition_variable m_SpaceCV;
    std::condition_variable m_WriteCV;
    std::atomic<bool> m_Abort{false};
    bool m_FinishRequested = false;
    bool m_ThreadsStarted = false;
    bool m_Finished = false;
    std::optional<Error> m_FatalError;

    uint64_t m_NextSubmitSeq = 0;
    uint64_t m_NextWrittenSeq = 0;
    size_t m_InflightBytes = 0;
    size_t m_InflightItems = 0;
    std::deque<FileTask> m_FileTasks;
    std::unordered_map<uint64_t, CompletedFile> m_CompletedFiles;

    // Block-level parallel DEFLATE state (reuses m_Workers during AddStreamedFile).
    std::deque<DeflateBlockTask> m_BlockTasks;
    std::unordered_map<uint64_t, DeflateBlockResult> m_CompletedBlocks;
    size_t m_ActiveBlockWorkers = 0;
    bool m_BlockAbort = false;

    std::vector<std::thread> m_Workers;
    std::thread m_WriterThread;
};

} // namespace nc::ops
