// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <Base/Error.h>
#include <VFS/FileWindow.h>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <list>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

namespace nc::viewer {

enum class TableEncoding : uint8_t {
    UTF8 = 0,
    GB18030 = 1,
    UTF16LE = 2,
    UTF16BE = 3,
    Windows1252 = 4,
    ShiftJIS = 5,
    ISO8859_1 = 6,
};

struct TableEncodingDetection {
    TableEncoding encoding = TableEncoding::UTF8;
    size_t bom_bytes = 0;
};

struct TableDialect {
    char delimiter = ',';
    TableEncoding encoding = TableEncoding::UTF8;
    size_t bom_bytes = 0;
    bool has_header = true;

    bool operator==(const TableDialect &_rhs) const noexcept = default;
};

// Pure random-access byte source for TableDocument (must be thread-safe for ReadAt).
class TableByteSource
{
public:
    virtual ~TableByteSource() = default;
    [[nodiscard]] virtual uint64_t Size() const noexcept = 0;
    [[nodiscard]] virtual std::expected<size_t, Error> ReadAt(uint64_t _offset, void *_dst, size_t _size) const = 0;
};

class MemoryTableByteSource final : public TableByteSource
{
public:
    explicit MemoryTableByteSource(std::vector<uint8_t> _bytes) noexcept;
    explicit MemoryTableByteSource(std::string_view _text);

    [[nodiscard]] uint64_t Size() const noexcept override;
    [[nodiscard]] std::expected<size_t, Error> ReadAt(uint64_t _offset, void *_dst, size_t _size) const override;

private:
    std::vector<uint8_t> m_Bytes;
};

// Creates a thread-safe TableByteSource backed by a FileWindow / VFSFile.
// Random-access native files read lock-free via ReadAt(pread); non-native random VFS files
// serialize ReadAt; sequential VFS streams are materialized up to _max_sequential_bytes.
[[nodiscard]] std::expected<std::shared_ptr<TableByteSource>, Error>
MakeVFSTableByteSource(const std::shared_ptr<nc::vfs::FileWindow> &_file_window,
                       size_t _max_sequential_bytes = 64ULL * 1024 * 1024);

struct TableRow {
    std::vector<std::string> cells; // UTF-8 decoded cell strings
    bool truncated = false;
};

struct TableIndexProgress {
    uint64_t indexed_rows = 0; // raw rows including header row (if present)
    uint64_t indexed_bytes = 0;
    uint64_t total_bytes = 0;
    size_t max_columns = 0;
    bool complete = false;
    bool cancelled = false;
};

struct TableSortSpec {
    int column = -1; // -1 = unsorted (natural file order)
    bool ascending = true;

    bool operator==(const TableSortSpec &_rhs) const noexcept = default;
};

struct TableFilterSpec {
    std::string query;
    bool case_sensitive = false;
    bool is_regex = false;

    [[nodiscard]] bool Active() const noexcept { return !query.empty(); }
    bool operator==(const TableFilterSpec &_rhs) const noexcept = default;
};

struct TableViewResult {
    std::vector<uint32_t> row_indices; // indices into 0-based data rows
    bool is_identity = true;           // true when unfiltered & unsorted
    bool complete = true;
    bool cancelled = false;
    bool invalid_regex = false;
    std::string error_message;
};

struct TableCellCoord {
    uint64_t row = 0; // 0-based display row
    size_t col = 0;   // 0-based column

    bool operator==(const TableCellCoord &_rhs) const noexcept = default;
};

struct TableSearchMatch {
    uint64_t row = 0; // 0-based display row
    size_t col = 0;   // 0-based column
    size_t byte_offset = 0;
    size_t byte_length = 0;
};

struct TableSearchResult {
    std::vector<TableSearchMatch> matches;
    size_t total_matches = 0;
    uint64_t scanned_rows = 0;
    bool capped = false;
    bool cancelled = false;
    bool invalid_regex = false;
    std::string error_message;
};

struct TableCellMatchRange {
    size_t byte_offset = 0;
    size_t byte_length = 0;
};

// Precompiled literal or linear-time regex matcher for CSV/TSV cell strings.
// Thread-safe for concurrent Matches() / FindMatches() calls after Compile().
class TableCellMatcher
{
public:
    TableCellMatcher() noexcept;
    ~TableCellMatcher();
    TableCellMatcher(TableCellMatcher &&) noexcept;
    TableCellMatcher &operator=(TableCellMatcher &&) noexcept;
    TableCellMatcher(const TableCellMatcher &) = delete;
    TableCellMatcher &operator=(const TableCellMatcher &) = delete;

    [[nodiscard]] static std::expected<TableCellMatcher, std::string>
    Compile(std::string_view _query_utf8, bool _case_sensitive, bool _is_regex);

    [[nodiscard]] bool Empty() const noexcept;
    [[nodiscard]] bool IsRegex() const noexcept;
    [[nodiscard]] bool CaseSensitive() const noexcept;
    [[nodiscard]] std::string_view Query() const noexcept;

    [[nodiscard]] bool Matches(std::string_view _cell_utf8) const noexcept;
    void
    FindMatches(std::string_view _cell_utf8, std::vector<TableCellMatchRange> &_out, size_t _max_matches = 256) const;
    [[nodiscard]] std::vector<TableCellMatchRange> FindMatches(std::string_view _cell_utf8,
                                                               size_t _max_matches = 256) const;

private:
    struct Impl;
    std::unique_ptr<Impl> m_Impl;
};

// Encoding and dialect helpers (exposed for direct unit testing).
[[nodiscard]] TableEncodingDetection DetectTableEncoding(std::span<const uint8_t> _sample,
                                                         bool _is_eof = true) noexcept;
[[nodiscard]] std::string DecodeTableBytesToUTF8(std::span<const uint8_t> _bytes, TableEncoding _encoding);
[[nodiscard]] TableDialect
DetectTableDialect(std::span<const uint8_t> _sample, std::string_view _filename_hint, bool _is_eof = true);

// Scans raw row byte spans [start, end) from _source using RFC 4180 rules.
// When _force_scalar is true, bypasses ARM NEON fast-skip for differential testing.
struct TableRowByteSpan {
    uint64_t start = 0;
    uint64_t end = 0; // exclusive, includes line terminator
};

[[nodiscard]] std::vector<TableRowByteSpan>
ScanTableRowSpansForTesting(std::span<const uint8_t> _bytes, const TableDialect &_dialect, bool _force_scalar = false);

// Parses one raw row byte slice into UTF-8 decoded cells.
[[nodiscard]] TableRow
ParseTableRowBytes(std::span<const uint8_t> _row_bytes, const TableDialect &_dialect, size_t _max_cell_bytes = 65536);

// Finds all non-overlapping match byte ranges inside a single UTF-8 cell string.
[[nodiscard]] std::vector<TableCellMatchRange>
FindCellMatches(std::string_view _cell_utf8, std::string_view _query_utf8, bool _case_sensitive, bool _is_regex);

// Formats a rectangular selection of UTF-8 cell rows as TSV or RFC 4180 CSV.
[[nodiscard]] std::string FormatRowsAsTSV(const std::vector<std::vector<std::string>> &_rows);
[[nodiscard]] std::string FormatRowsAsCSV(const std::vector<std::vector<std::string>> &_rows, char _delimiter = ',');

// Thread-safe streaming CSV/TSV document with sparse 64-row checkpoint index,
// bounded LRU decoded block cache, background indexing, sorting, filtering, and cell search.
class TableDocument
{
public:
    static constexpr size_t kCheckpointStride = 64;
    static constexpr size_t kInitialSyncScanBytes = 256ULL * 1024;
    static constexpr size_t kInitialSyncMaxRows = 1000;
    static constexpr size_t kMaxSingleRowBytes = 4ULL * 1024 * 1024;
    static constexpr size_t kDefaultMaxCellBytes = 65536;

    TableDocument(std::shared_ptr<TableByteSource> _source, TableDialect _dialect);
    ~TableDocument();

    TableDocument(const TableDocument &) = delete;
    TableDocument &operator=(const TableDocument &) = delete;

    [[nodiscard]] static std::expected<std::shared_ptr<TableDocument>, Error>
    Open(std::shared_ptr<TableByteSource> _source,
         std::string_view _filename_hint,
         std::optional<TableDialect> _override_dialect = std::nullopt);

    // Starts background scanning of the remainder of the file beyond the initial sync prefix.
    // _on_progress is called from the worker thread periodically and once on completion.
    void StartBackgroundIndexing(std::function<void(const TableIndexProgress &)> _on_progress = nullptr);
    void CancelBackgroundIndexing();
    void WaitForBackgroundIndexing();

    [[nodiscard]] TableDialect Dialect() const noexcept;
    [[nodiscard]] uint64_t FileSize() const noexcept;
    [[nodiscard]] TableIndexProgress IndexProgress() const noexcept;

    // Number of data rows currently indexed (excludes header row when has_header == true).
    [[nodiscard]] uint64_t DataRowCount() const noexcept;
    [[nodiscard]] size_t ColumnCount() const noexcept;

    // Column header title (returns "Column N" if beyond header row or has_header == false).
    [[nodiscard]] std::string ColumnHeader(size_t _col) const;
    [[nodiscard]] bool IsColumnNumeric(size_t _col) const noexcept;
    void CopyNumericColumns(size_t _first_col, size_t _count, std::vector<uint8_t> &_out) const;
    [[nodiscard]] size_t SampledColumnChars(size_t _col) const noexcept;

    // Toggle header interpretation without re-scanning the file.
    void SetHasHeader(bool _has_header);

    // Random-access decoded data row (0-based, excluding header if has_header == true).
    // Returns nullptr if out of range or I/O error.
    [[nodiscard]] std::shared_ptr<const TableRow> GetDataRow(uint64_t _data_row_index) const;

    // Convenience: fetches an untruncated single cell string (up to kMaxSingleRowBytes) for clipboard/detail view.
    [[nodiscard]] std::string GetFullCellText(uint64_t _data_row_index, size_t _col) const;

    // Builds a filtered and/or sorted view by streaming sequentially across all currently indexed rows.
    [[nodiscard]] TableViewResult
    BuildView(const TableSortSpec &_sort, const TableFilterSpec &_filter, const std::atomic<bool> &_cancel) const;

    // Searches all cells across the given view (pass empty _view_rows with _use_identity == true for file order).
    [[nodiscard]] TableSearchResult SearchCells(std::string_view _query_utf8,
                                                bool _case_sensitive,
                                                bool _is_regex,
                                                const std::vector<uint32_t> &_view_rows,
                                                bool _use_identity,
                                                const std::atomic<bool> &_cancel,
                                                size_t _max_matches = 10000) const;

private:
    struct DecodedBlock {
        uint64_t block_index = 0;
        std::vector<std::shared_ptr<const TableRow>> rows;
        size_t approx_bytes = 0;
    };

    void RunInitialSyncScan();
    void RefreshHeaderAndColumnSamples();
    std::shared_ptr<const TableRow> GetRawRow(uint64_t _raw_row_index) const;
    std::vector<uint8_t> ReadRawRowBytes(uint64_t _raw_row_index) const;

    std::shared_ptr<TableByteSource> m_Source;
    TableDialect m_Dialect;

    // Protected by m_IndexMutex.
    mutable std::mutex m_IndexMutex;
    std::vector<uint64_t> m_Checkpoints; // byte offset of raw row k * kCheckpointStride
    uint64_t m_TotalRawRows = 0;
    uint64_t m_IndexedBytes = 0;
    size_t m_MaxColumns = 0;
    bool m_IndexComplete = false;
    bool m_IndexCancelled = false;

    // Header and column display metadata (protected by m_MetaMutex).
    mutable std::mutex m_MetaMutex;
    std::vector<std::string> m_HeaderCells;
    std::vector<bool> m_NumericColumns;
    std::vector<size_t> m_SampledColumnChars;

    // Bounded LRU cache of decoded 64-row blocks (protected by m_CacheMutex).
    mutable std::mutex m_CacheMutex;
    static constexpr size_t kMaxCacheBlocks = 64;
    static constexpr size_t kMaxCacheBytes = 16ULL * 1024 * 1024;
    mutable std::list<DecodedBlock> m_BlockLRU;
    mutable std::unordered_map<uint64_t, std::list<DecodedBlock>::iterator> m_BlockMap;
    mutable size_t m_CacheBytes = 0;

    // Background indexing worker state.
    std::atomic<bool> m_CancelFlag{false};
    std::mutex m_IndexThreadMutex;
    std::thread m_IndexThread;
};

} // namespace nc::viewer
