// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Viewer/TableDocument.h>
#include <atomic>
#include <string>
#include <vector>

using namespace nc::viewer;

#define PREFIX "TableDocument "

namespace {

std::vector<uint8_t> MakeUTF16Bytes(std::u16string_view _text, bool _big_endian, bool _with_bom)
{
    std::vector<uint8_t> out;
    out.reserve(_text.size() * 2 + (_with_bom ? 2 : 0));
    if( _with_bom ) {
        out.push_back(_big_endian ? 0xFE : 0xFF);
        out.push_back(_big_endian ? 0xFF : 0xFE);
    }
    for( const char16_t u : _text ) {
        const auto hi = static_cast<uint8_t>((u >> 8) & 0xFF);
        const auto lo = static_cast<uint8_t>(u & 0xFF);
        if( _big_endian ) {
            out.push_back(hi);
            out.push_back(lo);
        }
        else {
            out.push_back(lo);
            out.push_back(hi);
        }
    }
    return out;
}

} // namespace

TEST_CASE(PREFIX "Detects UTF-8, UTF-8 BOM, UTF-16LE/BE, GB18030, and Windows-1252")
{
    SECTION("UTF-8 with BOM")
    {
        const std::vector<uint8_t> bytes = {0xEF, 0xBB, 0xBF, 'a', ',', 'b', '\n', '1', ',', '2'};
        const auto det = DetectTableEncoding(bytes, true);
        CHECK(det.encoding == TableEncoding::UTF8);
        CHECK(det.bom_bytes == 3);
    }

    SECTION("UTF-16LE and UTF-16BE with and without BOM")
    {
        const auto le_bom = MakeUTF16Bytes(u"name,val\r\nalpha,10\r\n", false, true);
        const auto det_le = DetectTableEncoding(le_bom, true);
        CHECK(det_le.encoding == TableEncoding::UTF16LE);
        CHECK(det_le.bom_bytes == 2);

        const auto be_bom = MakeUTF16Bytes(u"name,val\r\nalpha,10\r\n", true, true);
        const auto det_be = DetectTableEncoding(be_bom, true);
        CHECK(det_be.encoding == TableEncoding::UTF16BE);
        CHECK(det_be.bom_bytes == 2);

        const auto le_nobom = MakeUTF16Bytes(u"name,val\r\nalpha,10\r\n", false, false);
        CHECK(DetectTableEncoding(le_nobom, true).encoding == TableEncoding::UTF16LE);

        const auto be_nobom = MakeUTF16Bytes(u"name,val\r\nalpha,10\r\n", true, false);
        CHECK(DetectTableEncoding(be_nobom, true).encoding == TableEncoding::UTF16BE);
    }

    SECTION("GB18030 Chinese CSV vs Western Windows-1252")
    {
        // "姓名,城市,金额\r\n张三,北京,123.45\r\n" encoded in GBK/GB18030:
        // 姓=D0D5 名=C3FB 城=B3C7 市=CAD0 金=BDF0 额=B6EE 张=D5C5 三=C8FD 北=B1B1 京=BEA9
        const std::vector<uint8_t> gbk = {
            0xD0, 0xD5, 0xC3, 0xFB, ',',  0xB3, 0xC7, 0xCA, 0xD0, ',', 0xBD, 0xF0, 0xB6, 0xEE, '\r', '\n', 0xD5,
            0xC5, 0xC8, 0xFD, ',',  0xB1, 0xB1, 0xBE, 0xA9, ',',  '1', '2',  '3',  '.',  '4',  '5',  '\r', '\n',
        };
        const auto det = DetectTableEncoding(gbk, true);
        CHECK(det.encoding == TableEncoding::GB18030);
        CHECK(det.bom_bytes == 0);

        auto src = std::make_shared<MemoryTableByteSource>(gbk);
        auto doc_exp = TableDocument::Open(src, "sales.csv");
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;
        CHECK(doc->Dialect().encoding == TableEncoding::GB18030);
        CHECK(doc->Dialect().delimiter == ',');
        CHECK(doc->Dialect().has_header == true);
        CHECK(doc->ColumnHeader(0) == "姓名");
        CHECK(doc->ColumnHeader(1) == "城市");
        CHECK(doc->ColumnHeader(2) == "金额");
        REQUIRE(doc->DataRowCount() == 1);
        const auto r0 = doc->GetDataRow(0);
        REQUIRE(r0 != nullptr);
        REQUIRE(r0->cells.size() == 3);
        CHECK(r0->cells[0] == "张三");
        CHECK(r0->cells[1] == "北京");
        CHECK(r0->cells[2] == "123.45");

        // Windows-1252: "name,city\ncafé,München\n" (é=0xE9, ü=0xFC) must NOT misclassify as GB18030.
        const std::vector<uint8_t> cp1252 = {
            'n', 'a',  'm', 'e', ',',  'c', 'i', 't', 'y', '\n', 'c',  'a',
            'f', 0xE9, ',', 'M', 0xFC, 'n', 'c', 'h', 'e', 'n',  '\n',
        };
        CHECK(DetectTableEncoding(cp1252, true).encoding == TableEncoding::Windows1252);
    }

    SECTION("GB18030 pipe-delimited CSV does not split on 0x7C trailing byte inside CJK character")
    {
        // GBK 0x81 0x7C is a valid CJK character whose second byte is 0x7C ('|').
        const std::vector<uint8_t> gbk_pipe = {
            0xD0,
            0xD5,
            '|',
            0xB3,
            0xC7,
            '\n', // 姓|城
            0x81,
            0x7C,
            '|',
            0xB1,
            0xB1,
            '\n', // <char 0x817C>|北
        };
        TableDialect dialect;
        dialect.delimiter = '|';
        dialect.encoding = TableEncoding::GB18030;
        dialect.has_header = true;

        auto src = std::make_shared<MemoryTableByteSource>(gbk_pipe);
        auto doc_exp = TableDocument::Open(src, "pipe.psv", dialect);
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;
        CHECK(doc->ColumnCount() == 2);
        REQUIRE(doc->DataRowCount() == 1);
        const auto row = doc->GetDataRow(0);
        REQUIRE(row != nullptr);
        CHECK(row->cells.size() == 2);
        CHECK(row->cells[1] == "北");
        CHECK_FALSE(row->cells[0].empty());
    }
}

TEST_CASE(PREFIX "Detects delimiters, headers, and handles native UTF-16LE/BE streaming")
{
    SECTION("TSV, semicolon CSV, pipe PSV, and headerless numeric table")
    {
        const std::string tsv = "id\tname\tscore\n1\tAlice\t98.5\n2\tBob\t87.0\n";
        const auto d_tsv = DetectTableDialect(
            std::span<const uint8_t>{reinterpret_cast<const uint8_t *>(tsv.data()), tsv.size()}, "data.tsv", true);
        CHECK(d_tsv.delimiter == '\t');
        CHECK(d_tsv.has_header == true);

        const std::string semi = "a;b;c\n1;2;3\n4;5;6\n";
        const auto d_semi = DetectTableDialect(
            std::span<const uint8_t>{reinterpret_cast<const uint8_t *>(semi.data()), semi.size()}, "eu.csv", true);
        CHECK(d_semi.delimiter == ';');
        CHECK(d_semi.has_header == true);

        const std::string numeric_only = "10,20,30\n40,50,60\n";
        const auto d_num = DetectTableDialect(
            std::span<const uint8_t>{reinterpret_cast<const uint8_t *>(numeric_only.data()), numeric_only.size()},
            "matrix.csv",
            true);
        CHECK(d_num.delimiter == ',');
        CHECK(d_num.has_header == false);
    }

    SECTION("UTF-16LE with quoted multiline field and escaped quotes")
    {
        const auto utf16 = MakeUTF16Bytes(u"k,v\r\n1,\"hello\r\n\"\"world\"\"\"\r\n2,plain", false, true);
        auto src = std::make_shared<MemoryTableByteSource>(utf16);
        auto doc_exp = TableDocument::Open(src, "u16.csv");
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;
        CHECK(doc->Dialect().encoding == TableEncoding::UTF16LE);
        CHECK(doc->ColumnHeader(0) == "k");
        CHECK(doc->ColumnHeader(1) == "v");
        REQUIRE(doc->DataRowCount() == 2);
        const auto r0 = doc->GetDataRow(0);
        REQUIRE(r0 != nullptr);
        REQUIRE(r0->cells.size() == 2);
        CHECK(r0->cells[0] == "1");
        CHECK(r0->cells[1] == "hello\r\n\"world\"");
        const auto r1 = doc->GetDataRow(1);
        REQUIRE(r1 != nullptr);
        CHECK(r1->cells[0] == "2");
        CHECK(r1->cells[1] == "plain");
    }
}

TEST_CASE(PREFIX "ARM NEON and scalar row boundary scanners match bit-for-bit on RFC 4180 cases")
{
    std::string payload = "col1,col2,col3,col4\r\n";
    payload += "aaaaaaaaaaaaaaaaaaaaaaaa,bbbbbbbbbbbbbbbbbbbbbbbb,\"quoted,with,commas and \"\"quotes\"\" "
               "and\r\nnewline inside long quoted text 0123456789abcdef\",end1\r\n";
    payload += ",empty_first,,\n";
    payload += "\"multi\nline\r\nthree\",normal_long_text_without_delimiters_0123456789abcdef,42,tail\r";
    payload += "no_final_newline,second,third,fourth";

    TableDialect dialect;
    dialect.delimiter = ',';
    dialect.encoding = TableEncoding::UTF8;
    const std::span<const uint8_t> bytes{reinterpret_cast<const uint8_t *>(payload.data()), payload.size()};

    const auto neon_spans = ScanTableRowSpansForTesting(bytes, dialect, false);
    const auto scalar_spans = ScanTableRowSpansForTesting(bytes, dialect, true);
    REQUIRE(neon_spans.size() == scalar_spans.size());
    REQUIRE(neon_spans.size() == 5);
    for( size_t i = 0; i < neon_spans.size(); ++i ) {
        CHECK(neon_spans[i].start == scalar_spans[i].start);
        CHECK(neon_spans[i].end == scalar_spans[i].end);
    }

    auto src = std::make_shared<MemoryTableByteSource>(payload);
    auto doc_exp = TableDocument::Open(src, "rfc.csv");
    REQUIRE(doc_exp.has_value());
    const auto &doc = *doc_exp;
    REQUIRE(doc->DataRowCount() == 4);
    const auto r0 = doc->GetDataRow(0);
    REQUIRE(r0 != nullptr);
    REQUIRE(r0->cells.size() == 4);
    CHECK(r0->cells[2] == "quoted,with,commas and \"quotes\" and\r\nnewline inside long quoted text 0123456789abcdef");
    const auto r1 = doc->GetDataRow(1);
    REQUIRE(r1 != nullptr);
    REQUIRE(r1->cells.size() == 4);
    CHECK(r1->cells[0].empty());
    CHECK(r1->cells[1] == "empty_first");
    CHECK(r1->cells[2].empty());
    CHECK(r1->cells[3].empty());
    const auto r3 = doc->GetDataRow(3);
    REQUIRE(r3 != nullptr);
    CHECK(r3->cells[0] == "no_final_newline");
    CHECK(r3->cells[3] == "fourth");
}

TEST_CASE(PREFIX "Two-phase background indexing, sparse 64-row checkpoints, sorting, filtering, and search")
{
    // Build a 3,000-row CSV (~320 KiB) so initial sync scan stops early and background indexing completes the rest.
    std::string csv = "id,name,amount,note\r\n";
    csv.reserve(350000);
    for( int i = 0; i < 3000; ++i ) {
        csv += std::to_string(i);
        csv += ",item_";
        csv += std::to_string(2999 - i);
        csv += ',';
        if( i % 500 == 0 ) {
            // empty amount to verify empty cells sort last
        }
        else {
            csv += std::to_string((i * 17) % 1000);
            csv += ".5";
        }
        csv += ",padding_payload_for_chunk_spanning_row_";
        csv += std::to_string(i);
        csv += "_abcdefghijklmnopqrstuvwxyz0123456789\r\n";
    }

    auto src = std::make_shared<MemoryTableByteSource>(csv);
    auto doc_exp = TableDocument::Open(src, "big.csv");
    REQUIRE(doc_exp.has_value());
    const auto &doc = *doc_exp;

    // Initial sync scan must have stopped early while still exposing first rows immediately.
    const auto initial = doc->IndexProgress();
    CHECK(initial.complete == false);
    CHECK(doc->DataRowCount() > 0);
    CHECK(doc->DataRowCount() <= TableDocument::kInitialSyncMaxRows);
    CHECK(doc->IsColumnNumeric(0) == true);
    CHECK(doc->IsColumnNumeric(1) == false);
    CHECK(doc->IsColumnNumeric(2) == true);

    std::atomic<bool> saw_complete{false};
    doc->StartBackgroundIndexing([&](const TableIndexProgress &_p) {
        if( _p.complete )
            saw_complete.store(true, std::memory_order_release);
    });
    doc->WaitForBackgroundIndexing();

    CHECK(saw_complete.load(std::memory_order_acquire) == true);
    CHECK(doc->IndexProgress().complete == true);
    CHECK(doc->DataRowCount() == 3000);
    CHECK(doc->ColumnCount() == 4);

    // Random access across sparse 64-row checkpoint boundaries.
    for( const uint64_t idx : {uint64_t{0},
                               uint64_t{63},
                               uint64_t{64},
                               uint64_t{65},
                               uint64_t{999},
                               uint64_t{1000},
                               uint64_t{2048},
                               uint64_t{2999}} ) {
        const auto row = doc->GetDataRow(idx);
        REQUIRE(row != nullptr);
        REQUIRE(row->cells.size() == 4);
        CHECK(row->cells[0] == std::to_string(idx));
        CHECK(row->cells[1] == ("item_" + std::to_string(2999 - idx)));
    }

    // Header toggle updates DataRowCount without losing rows.
    doc->SetHasHeader(false);
    CHECK(doc->DataRowCount() == 3001);
    CHECK(doc->ColumnHeader(0) == "Column 1");
    CHECK(doc->GetDataRow(0)->cells[0] == "id");
    doc->SetHasHeader(true);
    CHECK(doc->DataRowCount() == 3000);
    CHECK(doc->ColumnHeader(0) == "id");

    // Numeric ascending sort on column 2 (empty cells must sort last!).
    std::atomic<bool> cancel{false};
    const auto sorted_asc = doc->BuildView(TableSortSpec{.column = 2, .ascending = true}, TableFilterSpec{}, cancel);
    CHECK(sorted_asc.complete == true);
    CHECK(sorted_asc.is_identity == false);
    REQUIRE(sorted_asc.row_indices.size() == 3000);
    CHECK(doc->GetDataRow(sorted_asc.row_indices.front())->cells[2] == "1.5");
    CHECK(doc->GetDataRow(sorted_asc.row_indices.back())->cells[2].empty());

    // Filter + descending sort.
    const auto filtered =
        doc->BuildView(TableSortSpec{.column = 0, .ascending = false},
                       TableFilterSpec{.query = "row_299", .case_sensitive = false, .is_regex = false},
                       cancel);
    CHECK(filtered.complete == true);
    // Matches row_299 + row_2990..row_2999 = 11 rows.
    REQUIRE(filtered.row_indices.size() == 11);
    CHECK(filtered.row_indices.front() == 2999);
    CHECK(filtered.row_indices.back() == 299);

    // Regex filter + invalid regex error.
    const auto rx_view = doc->BuildView(
        TableSortSpec{}, TableFilterSpec{.query = "item_299[89]$", .case_sensitive = false, .is_regex = true}, cancel);
    CHECK(rx_view.invalid_regex == false);
    REQUIRE(rx_view.row_indices.size() == 2);

    const auto bad_rx =
        doc->BuildView(TableSortSpec{}, TableFilterSpec{.query = "[unclosed", .is_regex = true}, cancel);
    CHECK(bad_rx.invalid_regex == true);
    CHECK_FALSE(bad_rx.error_message.empty());

    // Cell search across filtered view.
    const auto search = doc->SearchCells("ITEM_0", false, false, filtered.row_indices, false, cancel);
    REQUIRE(search.matches.size() == 1);
    CHECK(search.matches[0].row == 0); // row 2999 is display row 0 in desc-sorted filtered view (item_0)
    CHECK(search.matches[0].col == 1);
    CHECK(search.matches[0].byte_offset == 0);
    CHECK(search.matches[0].byte_length == 6);
}

TEST_CASE(PREFIX "Formats rectangular cell selections as TSV and RFC 4180 CSV")
{
    const std::vector<std::vector<std::string>> rows = {
        {"plain", "a,b", "say \"hi\""},
        {"line1\nline2", "tab\there", "42"},
    };
    CHECK(FormatRowsAsTSV(rows) == "plain\ta,b\t\"say \"\"hi\"\"\"\n\"line1\nline2\"\t\"tab\there\"\t42");
    CHECK(FormatRowsAsCSV(rows, ',') == "plain,\"a,b\",\"say \"\"hi\"\"\"\n\"line1\nline2\",tab\there,42");
}

TEST_CASE(PREFIX "Emits single-column empty quoted rows in UTF-8 and UTF-16 while skipping truly blank lines")
{
    SECTION("UTF-8 single-column empty quoted row matches NEON and scalar scanners")
    {
        const std::string csv = "col\n\"\"\nval\n";
        TableDialect dialect;
        dialect.delimiter = ',';
        dialect.encoding = TableEncoding::UTF8;
        dialect.has_header = true;

        const std::span<const uint8_t> bytes{reinterpret_cast<const uint8_t *>(csv.data()), csv.size()};
        const auto neon_spans = ScanTableRowSpansForTesting(bytes, dialect, false);
        const auto scalar_spans = ScanTableRowSpansForTesting(bytes, dialect, true);
        REQUIRE(neon_spans.size() == 3);
        REQUIRE(scalar_spans.size() == 3);
        for( size_t i = 0; i < 3; ++i ) {
            CHECK(neon_spans[i].start == scalar_spans[i].start);
            CHECK(neon_spans[i].end == scalar_spans[i].end);
        }

        auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(csv), "single.csv", dialect);
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;
        REQUIRE(doc->DataRowCount() == 2);
        const auto r0 = doc->GetDataRow(0);
        REQUIRE(r0 != nullptr);
        REQUIRE(r0->cells.size() == 1);
        CHECK(r0->cells[0].empty());
        const auto r1 = doc->GetDataRow(1);
        REQUIRE(r1 != nullptr);
        REQUIRE(r1->cells.size() == 1);
        CHECK(r1->cells[0] == "val");

        // Truly blank line without quotes is still skipped.
        const std::string with_blank = "col\n\nval\n";
        auto blank_doc = TableDocument::Open(std::make_shared<MemoryTableByteSource>(with_blank), "blank.csv", dialect);
        REQUIRE(blank_doc.has_value());
        REQUIRE((*blank_doc)->DataRowCount() == 1);
        CHECK((*blank_doc)->GetDataRow(0)->cells[0] == "val");
    }

    SECTION("UTF-16LE and UTF-16BE single-column empty quoted rows")
    {
        for( const bool be : {false, true} ) {
            const auto bytes = MakeUTF16Bytes(u"col\r\n\"\"\r\nval\r\n", be, true);
            TableDialect dialect;
            dialect.delimiter = ',';
            dialect.encoding = be ? TableEncoding::UTF16BE : TableEncoding::UTF16LE;
            dialect.bom_bytes = 2;
            dialect.has_header = true;

            auto doc_exp =
                TableDocument::Open(std::make_shared<MemoryTableByteSource>(bytes), "u16_empty.csv", dialect);
            REQUIRE(doc_exp.has_value());
            const auto &doc = *doc_exp;
            REQUIRE(doc->DataRowCount() == 2);
            const auto r0 = doc->GetDataRow(0);
            REQUIRE(r0 != nullptr);
            REQUIRE(r0->cells.size() == 1);
            CHECK(r0->cells[0].empty());
            const auto r1 = doc->GetDataRow(1);
            REQUIRE(r1 != nullptr);
            REQUIRE(r1->cells.size() == 1);
            CHECK(r1->cells[0] == "val");

            // Truly blank UTF-16 line is still skipped.
            const auto blank_bytes = MakeUTF16Bytes(u"col\r\n\r\nval\r\n", be, true);
            auto blank_doc =
                TableDocument::Open(std::make_shared<MemoryTableByteSource>(blank_bytes), "u16_blank.csv", dialect);
            REQUIRE(blank_doc.has_value());
            REQUIRE((*blank_doc)->DataRowCount() == 1);
            CHECK((*blank_doc)->GetDataRow(0)->cells[0] == "val");
        }
    }
}

TEST_CASE(PREFIX "Reads final row without trailing newline when block exceeds 4 MiB")
{
    std::string payload = "k,v\n";
    const std::string big_val(size_t{1024} * 1024, 'a'); // 1 MiB per row
    payload.reserve((size_t{5} * 1024 * 1024) + 256);
    for( int i = 0; i < 5; ++i ) {
        payload += "r" + std::to_string(i) + ",";
        payload += big_val;
        payload.push_back('\n');
    }
    payload += "tail_key,tail_val"; // No trailing newline, >5 MiB into checkpoint block 0

    TableDialect dialect;
    dialect.delimiter = ',';
    dialect.encoding = TableEncoding::UTF8;
    dialect.has_header = true;

    auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(payload), "huge_block.csv", dialect);
    REQUIRE(doc_exp.has_value());
    const auto &doc = *doc_exp;
    doc->StartBackgroundIndexing();
    doc->WaitForBackgroundIndexing();

    REQUIRE(doc->IndexProgress().complete == true);
    REQUIRE(doc->DataRowCount() == 6);
    const auto last = doc->GetDataRow(5);
    REQUIRE(last != nullptr);
    REQUIRE(last->cells.size() == 2);
    CHECK(last->cells[0] == "tail_key");
    CHECK(last->cells[1] == "tail_val");
    CHECK(doc->GetFullCellText(5, 1) == "tail_val");
}

TEST_CASE(PREFIX "GB18030 pipe-delimited QuoteInQuoted and AfterQuoted skip 0x7C multibyte trail bytes")
{
    TableDialect dialect;
    dialect.delimiter = '|';
    dialect.encoding = TableEncoding::GB18030;
    dialect.has_header = false;

    // Malformed trailing GB18030 char (0x81 0x7C) directly in QuoteInQuoted and in AfterQuoted.
    const std::vector<uint8_t> raw = {
        '"', 'f', 'o', 'o', '"', 0x81, 0x7C, '|', 'b', 'a', 'r', '\n', '"',
        'b', 'a', 'z', '"', ' ', 0x81, 0x7C, '|', 'q', 'u', 'x', '\n',
    };
    const auto spans = ScanTableRowSpansForTesting(raw, dialect, true);
    REQUIRE(spans.size() == 2);

    auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(raw), "malformed.psv", dialect);
    REQUIRE(doc_exp.has_value());
    const auto &doc = *doc_exp;
    CHECK(doc->ColumnCount() == 2);
    REQUIRE(doc->DataRowCount() == 2);

    const auto r0 = doc->GetDataRow(0);
    REQUIRE(r0 != nullptr);
    REQUIRE(r0->cells.size() == 2);
    CHECK(r0->cells[0] == "foo");
    CHECK(r0->cells[1] == "bar");

    const auto r1 = doc->GetDataRow(1);
    REQUIRE(r1 != nullptr);
    REQUIRE(r1->cells.size() == 2);
    CHECK(r1->cells[0] == "baz");
    CHECK(r1->cells[1] == "qux");
}

TEST_CASE(PREFIX "TableCellMatcher matches literal, regex, and invalid regex consistently with FindCellMatches")
{
    auto ranges_equal = [](const std::vector<TableCellMatchRange> &_a, const std::vector<TableCellMatchRange> &_b) {
        if( _a.size() != _b.size() )
            return false;
        for( size_t i = 0; i < _a.size(); ++i ) {
            if( _a[i].byte_offset != _b[i].byte_offset || _a[i].byte_length != _b[i].byte_length )
                return false;
        }
        return true;
    };

    SECTION("Case-insensitive literal")
    {
        const auto matcher_exp = TableCellMatcher::Compile("AbC", false, false);
        REQUIRE(matcher_exp.has_value());
        const auto &matcher = *matcher_exp;
        CHECK_FALSE(matcher.Empty());
        CHECK(matcher.Matches("xxabcYY"));
        CHECK_FALSE(matcher.Matches("xxabYY"));

        std::vector<TableCellMatchRange> out;
        matcher.FindMatches("abc_ABC_aBc", out);
        const auto legacy = FindCellMatches("abc_ABC_aBc", "AbC", false, false);
        CHECK(ranges_equal(out, legacy));
        REQUIRE(out.size() == 3);
        CHECK(out[0].byte_offset == 0);
        CHECK(out[0].byte_length == 3);
        CHECK(out[1].byte_offset == 4);
        CHECK(out[1].byte_length == 3);
        CHECK(out[2].byte_offset == 8);
        CHECK(out[2].byte_length == 3);
    }

    SECTION("Case-sensitive regex and invalid regex")
    {
        const auto rx_exp = TableCellMatcher::Compile("foo[0-9]+", true, true);
        REQUIRE(rx_exp.has_value());
        const auto &rx = *rx_exp;
        CHECK(rx.Matches("xfoo42y"));
        CHECK_FALSE(rx.Matches("xFOO42y"));
        std::vector<TableCellMatchRange> out;
        rx.FindMatches("foo1 foo23 bar", out);
        CHECK(ranges_equal(out, FindCellMatches("foo1 foo23 bar", "foo[0-9]+", true, true)));

        const auto bad_exp = TableCellMatcher::Compile("[unclosed", false, true);
        CHECK_FALSE(bad_exp.has_value());
        CHECK_FALSE(bad_exp.error().empty());
    }
}

TEST_CASE(PREFIX "Sort-only ExtractSingleColumn fast path handles quoted, numeric, UTF-16, and GB18030 pipe rows")
{
    SECTION("Quoted delimiters, escaped quotes, empty cells, and numeric column sort")
    {
        const std::string csv = "label,amount,note\n"
                                "\"b,1\",100,first\n"
                                "\"a\"\"2\",-5.5,second\n"
                                "c3,,empty_amount\n"
                                "\"a,0\",20,fourth\n";
        auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(csv), "sort.csv");
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;

        std::vector<uint8_t> numeric_flags;
        doc->CopyNumericColumns(0, 5, numeric_flags);
        REQUIRE(numeric_flags.size() == 5);
        CHECK(numeric_flags[0] == 0);
        CHECK(numeric_flags[1] == 1);
        CHECK(numeric_flags[2] == 0);
        CHECK(numeric_flags[3] == 0);
        CHECK(numeric_flags[4] == 0);

        std::atomic<bool> cancel{false};
        const auto by_amount_asc =
            doc->BuildView(TableSortSpec{.column = 1, .ascending = true}, TableFilterSpec{}, cancel);
        REQUIRE(by_amount_asc.row_indices == std::vector<uint32_t>{1, 3, 0, 2});

        const auto by_amount_desc =
            doc->BuildView(TableSortSpec{.column = 1, .ascending = false}, TableFilterSpec{}, cancel);
        REQUIRE(by_amount_desc.row_indices == std::vector<uint32_t>{0, 3, 1, 2});

        // Column 0 unescaped values: "a\"2" (row 1), "a,0" (row 3), "b,1" (row 0), "c3" (row 2)
        // ASCII '"' (0x22) < ',' (0x2C)
        const auto by_label_asc =
            doc->BuildView(TableSortSpec{.column = 0, .ascending = true}, TableFilterSpec{}, cancel);
        REQUIRE(by_label_asc.row_indices == std::vector<uint32_t>{1, 3, 0, 2});
    }

    SECTION("UTF-16LE sort-only matches decoded cell values")
    {
        const auto utf16 = MakeUTF16Bytes(u"k,v\r\n10,\"z,1\"\r\n2,\"a\"\"0\"\r\n30,m\r\n", false, true);
        auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(utf16), "u16sort.csv");
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;

        std::atomic<bool> cancel{false};
        const auto by_k = doc->BuildView(TableSortSpec{.column = 0, .ascending = true}, TableFilterSpec{}, cancel);
        REQUIRE(by_k.row_indices == std::vector<uint32_t>{1, 0, 2});

        const auto by_v = doc->BuildView(TableSortSpec{.column = 1, .ascending = true}, TableFilterSpec{}, cancel);
        REQUIRE(by_v.row_indices == std::vector<uint32_t>{1, 2, 0});
    }

    SECTION("GB18030 pipe-delimited sort-only does not split on 0x7C multibyte trail byte")
    {
        const std::vector<uint8_t> gbk_pipe = {
            0xD0,
            0xD5,
            '|',
            'n',
            '\n', // 姓|n
            0x81,
            0x7C,
            '|',
            '2',
            '0',
            '\n',
            0xB3,
            0xC7,
            '|',
            '5',
            '\n',
        };
        TableDialect dialect;
        dialect.delimiter = '|';
        dialect.encoding = TableEncoding::GB18030;
        dialect.has_header = true;
        auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(gbk_pipe), "gbk.psv", dialect);
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;

        std::atomic<bool> cancel{false};
        const auto sorted = doc->BuildView(TableSortSpec{.column = 1, .ascending = true}, TableFilterSpec{}, cancel);
        REQUIRE(sorted.row_indices == std::vector<uint32_t>{1, 0});
    }
}

TEST_CASE(PREFIX "Raw-row filter prefilter preserves exact semantics for escaped quotes, AfterQuoted, and encodings")
{
    SECTION("UTF-8 escaped quotes, quoted delimiter, and AfterQuoted trailing junk")
    {
        const std::string csv = "a,b\n"
                                "\"say \"\"hello\"\"\",ok\n"
                                "\"foo\"junk,bar\n"
                                "\"x,y\",z\n";
        auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(csv), "prefilter.csv");
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;
        std::atomic<bool> cancel{false};

        // Raw prefilter candidate passes to full parse, which rejects AfterQuoted "junk".
        const auto junk_res = doc->BuildView(
            TableSortSpec{}, TableFilterSpec{.query = "junk", .case_sensitive = false, .is_regex = false}, cancel);
        CHECK(junk_res.row_indices.empty());

        // Query with quote falls back to full parse and matches unescaped `"hello"`.
        const auto quote_res = doc->BuildView(
            TableSortSpec{}, TableFilterSpec{.query = "\"hello\"", .case_sensitive = false, .is_regex = false}, cancel);
        REQUIRE(quote_res.row_indices == std::vector<uint32_t>{0});

        // Query with delimiter falls back to full parse and matches `"x,y"`.
        const auto comma_res = doc->BuildView(
            TableSortSpec{}, TableFilterSpec{.query = "x,y", .case_sensitive = true, .is_regex = false}, cancel);
        REQUIRE(comma_res.row_indices == std::vector<uint32_t>{2});
    }

    SECTION("Windows-1252 non-ASCII query falls back to full decode and matches accurately")
    {
        const std::vector<uint8_t> cp1252 = {
            'n', 'a',  'm', 'e', ',',  'c', 'i', 't', 'y', '\n', 'c',  'a',
            'f', 0xE9, ',', 'M', 0xFC, 'n', 'c', 'h', 'e', 'n',  '\n',
        };
        auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(cp1252), "eu.csv");
        REQUIRE(doc_exp.has_value());
        const auto &doc = *doc_exp;
        REQUIRE(doc->Dialect().encoding == TableEncoding::Windows1252);

        std::atomic<bool> cancel{false};
        const auto res = doc->BuildView(
            TableSortSpec{}, TableFilterSpec{.query = "café", .case_sensitive = false, .is_regex = false}, cancel);
        REQUIRE(res.row_indices == std::vector<uint32_t>{0});
    }
}

TEST_CASE(PREFIX "Streaming SearchCells preserves display-row order and exact cap in identity and sorted modes")
{
    std::string csv = "id,tag\n";
    for( int i = 0; i < 120; ++i ) {
        csv += std::to_string(i);
        csv += ",hit_";
        csv += std::to_string(i);
        csv += "_hit\n";
    }
    auto doc_exp = TableDocument::Open(std::make_shared<MemoryTableByteSource>(csv), "search.csv");
    REQUIRE(doc_exp.has_value());
    const auto &doc = *doc_exp;
    doc->StartBackgroundIndexing();
    doc->WaitForBackgroundIndexing();

    std::atomic<bool> cancel{false};

    SECTION("Identity mode caps cleanly at _max_matches and preserves byte offsets")
    {
        const auto res = doc->SearchCells("hit", true, false, {}, true, cancel, 5);
        CHECK_FALSE(res.cancelled);
        CHECK(res.capped == true);
        REQUIRE(res.matches.size() == 5);
        CHECK(res.matches[0].row == 0);
        CHECK(res.matches[0].col == 1);
        CHECK(res.matches[0].byte_offset == 0);
        CHECK(res.matches[1].row == 0);
        CHECK(res.matches[1].byte_offset == 6);
        CHECK(res.matches[2].row == 1);
        CHECK(res.matches[4].row == 2);
        CHECK(res.matches[4].byte_offset == 0);
    }

    SECTION("Reverse-sorted mode capped at _max_matches returns smallest display rows in order")
    {
        const auto desc_view =
            doc->BuildView(TableSortSpec{.column = 0, .ascending = false}, TableFilterSpec{}, cancel);
        REQUIRE(desc_view.row_indices.size() == 120);
        REQUIRE(desc_view.row_indices[0] == 119);
        REQUIRE(desc_view.row_indices[1] == 118);

        // Each row has 2 matches ("hit" twice in col 1). Capping at 5 must yield disp rows 0,0,1,1,2
        // (corresponding to data rows 119, 118, 117 — NOT data rows 0, 1, 2!).
        const auto res = doc->SearchCells("hit", true, false, desc_view.row_indices, false, cancel, 5);
        CHECK_FALSE(res.cancelled);
        CHECK(res.capped == true);
        REQUIRE(res.matches.size() == 5);
        CHECK(res.matches[0].row == 0);
        CHECK(res.matches[0].byte_offset == 0);
        CHECK(res.matches[1].row == 0);
        CHECK(res.matches[1].byte_offset == 8); // "hit_119_hit" -> second "hit" at offset 8
        CHECK(res.matches[2].row == 1);
        CHECK(res.matches[2].byte_offset == 0);
        CHECK(res.matches[3].row == 1);
        CHECK(res.matches[3].byte_offset == 8); // "hit_118_hit"
        CHECK(res.matches[4].row == 2);
        CHECK(res.matches[4].byte_offset == 0);
    }
}

#undef PREFIX
