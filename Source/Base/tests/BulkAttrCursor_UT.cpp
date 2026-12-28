// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "UnitTests_main.h"
#include <Base/BulkAttrCursor.h>
#include <cerrno>
#include <cstring>
#include <sys/vnode.h>
#include <vector>

#ifdef PREFIX
#undef PREFIX
#endif
#define PREFIX "nc::base::BulkAttrCursor "

namespace {

template <typename T>
void Append(std::vector<char> &_buf, const T &_val)
{
    const size_t pos = _buf.size();
    _buf.resize(pos + sizeof(T));
    std::memcpy(_buf.data() + pos, &_val, sizeof(T));
}

std::vector<char>
MakeValidEntry(std::string_view _name, fsobj_type_t _type, off_t _size, uint32_t _err = 0, bool _include_err = false)
{
    std::vector<char> e;
    const uint32_t placeholder_len = 0;
    Append(e, placeholder_len);

    attribute_set_t attrs{};
    attrs.commonattr = ATTR_CMN_NAME | ATTR_CMN_OBJTYPE;
    if( _include_err )
        attrs.commonattr |= ATTR_CMN_ERROR;
    attrs.fileattr = ATTR_FILE_DATALENGTH;
    Append(e, attrs);

    if( _include_err )
        Append(e, _err);

    const size_t name_ref_pos = e.size();
    attrreference_t ref{};
    Append(e, ref);
    Append(e, _type);
    Append(e, _size);

    const size_t name_data_pos = e.size();
    ref.attr_dataoffset = static_cast<int32_t>(name_data_pos - name_ref_pos);
    ref.attr_length = static_cast<uint32_t>(_name.size() + 1);
    std::memcpy(e.data() + name_ref_pos, &ref, sizeof(ref));

    e.insert(e.end(), _name.begin(), _name.end());
    e.push_back('\0');

    const auto total_len = static_cast<uint32_t>(e.size());
    std::memcpy(e.data(), &total_len, sizeof(total_len));
    return e;
}

} // namespace

TEST_CASE(PREFIX "parses valid multi-entry batch cleanly")
{
    auto e1 = MakeValidEntry("hello.txt", VREG, 12345);
    auto e2 = MakeValidEntry("subdir", VDIR, 0, 0, true);
    std::vector<char> batch_buf;
    batch_buf.insert(batch_buf.end(), e1.begin(), e1.end());
    batch_buf.insert(batch_buf.end(), e2.begin(), e2.end());

    nc::base::BulkAttrBatch batch{batch_buf.data(), batch_buf.size(), 2};
    nc::base::BulkAttrEntry entry;

    REQUIRE(batch.Next(entry));
    CHECK(entry.ReadError() == 0);
    const char *cstr = nullptr;
    CHECK(entry.ReadStringRef(&cstr) == "hello.txt");
    REQUIRE(cstr != nullptr);
    CHECK(std::string_view{cstr} == "hello.txt");
    fsobj_type_t obj_type = VNON;
    REQUIRE(entry.Read(obj_type));
    CHECK(obj_type == VREG);
    off_t size = 0;
    REQUIRE(entry.Read(size));
    CHECK(size == 12345);

    REQUIRE(batch.Next(entry));
    CHECK(entry.ReadError() == 0);
    CHECK(entry.ReadStringRef() == "subdir");
    REQUIRE(entry.Read(obj_type));
    CHECK(obj_type == VDIR);

    CHECK_FALSE(batch.Next(entry));
    CHECK_FALSE(batch.Malformed());
}

TEST_CASE(PREFIX "reports non-zero ATTR_CMN_ERROR without aborting batch")
{
    auto bad = MakeValidEntry("secret", VREG, 0, EACCES, true);
    auto good = MakeValidEntry("ok.txt", VREG, 42);
    std::vector<char> buf;
    buf.insert(buf.end(), bad.begin(), bad.end());
    buf.insert(buf.end(), good.begin(), good.end());

    nc::base::BulkAttrBatch batch{buf.data(), buf.size(), 2};
    nc::base::BulkAttrEntry entry;

    REQUIRE(batch.Next(entry));
    CHECK(entry.ReadError() == EACCES);

    REQUIRE(batch.Next(entry));
    CHECK(entry.ReadError() == 0);
    CHECK(entry.ReadStringRef() == "ok.txt");
    CHECK_FALSE(batch.Malformed());
}

TEST_CASE(PREFIX "rejects truncated header, oversized length, and out-of-bounds attrreference")
{
    SECTION("truncated buffer header")
    {
        const char tiny[2] = {0, 0};
        nc::base::BulkAttrBatch batch{tiny, sizeof(tiny), 1};
        nc::base::BulkAttrEntry entry;
        CHECK_FALSE(batch.Next(entry));
        CHECK(batch.Malformed());
    }

    SECTION("entry length smaller than minimum header")
    {
        std::vector<char> buf(64, 0);
        const uint32_t bad_len = 8;
        std::memcpy(buf.data(), &bad_len, sizeof(bad_len));
        nc::base::BulkAttrBatch batch{buf.data(), buf.size(), 1};
        nc::base::BulkAttrEntry entry;
        CHECK_FALSE(batch.Next(entry));
        CHECK(batch.Malformed());
    }

    SECTION("entry length exceeding buffer size")
    {
        std::vector<char> buf(64, 0);
        const uint32_t bad_len = 1024;
        std::memcpy(buf.data(), &bad_len, sizeof(bad_len));
        nc::base::BulkAttrBatch batch{buf.data(), buf.size(), 1};
        nc::base::BulkAttrEntry entry;
        CHECK_FALSE(batch.Next(entry));
        CHECK(batch.Malformed());
    }

    SECTION("negative and out-of-bounds attrreference_t offsets")
    {
        auto e = MakeValidEntry("abc", VREG, 1);
        const size_t ref_pos = sizeof(uint32_t) + sizeof(attribute_set_t);

        // Negative offset
        auto neg = e;
        attrreference_t bad_ref{.attr_dataoffset = -16, .attr_length = 4};
        std::memcpy(neg.data() + ref_pos, &bad_ref, sizeof(bad_ref));
        nc::base::BulkAttrBatch b1{neg.data(), neg.size(), 1};
        nc::base::BulkAttrEntry entry;
        REQUIRE(b1.Next(entry));
        const char *cstr = nullptr;
        CHECK(entry.ReadStringRef(&cstr).empty());
        CHECK(cstr == nullptr);

        // Offset past entry_end
        auto oob = e;
        attrreference_t oob_ref{.attr_dataoffset = 9999, .attr_length = 4};
        std::memcpy(oob.data() + ref_pos, &oob_ref, sizeof(oob_ref));
        nc::base::BulkAttrBatch b2{oob.data(), oob.size(), 1};
        REQUIRE(b2.Next(entry));
        CHECK(entry.ReadStringRef(&cstr).empty());
        CHECK(cstr == nullptr);
    }

    SECTION("attr_length exceeding entry bounds is rejected instead of clamped")
    {
        auto e = MakeValidEntry("abc", VREG, 1);
        const size_t ref_pos = sizeof(uint32_t) + sizeof(attribute_set_t);
        attrreference_t ref{};
        std::memcpy(&ref, e.data() + ref_pos, sizeof(ref));
        ref.attr_length = 4096;
        std::memcpy(e.data() + ref_pos, &ref, sizeof(ref));

        nc::base::BulkAttrBatch batch{e.data(), e.size(), 1};
        nc::base::BulkAttrEntry entry;
        REQUIRE(batch.Next(entry));
        const char *cstr = nullptr;
        CHECK(entry.ReadStringRef(&cstr).empty());
        CHECK(cstr == nullptr);
    }

    SECTION("non-NUL-terminated attrreference_t string is rejected")
    {
        auto e = MakeValidEntry("abc", VREG, 1);
        const size_t ref_pos = sizeof(uint32_t) + sizeof(attribute_set_t);
        attrreference_t ref{};
        std::memcpy(&ref, e.data() + ref_pos, sizeof(ref));

        // Length excludes trailing NUL byte.
        auto short_len = e;
        attrreference_t no_nul_ref = ref;
        no_nul_ref.attr_length = 3;
        std::memcpy(short_len.data() + ref_pos, &no_nul_ref, sizeof(no_nul_ref));
        nc::base::BulkAttrBatch b1{short_len.data(), short_len.size(), 1};
        nc::base::BulkAttrEntry entry;
        REQUIRE(b1.Next(entry));
        const char *cstr = nullptr;
        CHECK(entry.ReadStringRef(&cstr).empty());
        CHECK(cstr == nullptr);

        // Overwrite trailing NUL byte within attr_length.
        auto missing_nul = e;
        missing_nul[ref_pos + static_cast<size_t>(ref.attr_dataoffset) + 3] = 'Z';
        nc::base::BulkAttrBatch b2{missing_nul.data(), missing_nul.size(), 1};
        REQUIRE(b2.Next(entry));
        CHECK(entry.ReadStringRef(&cstr).empty());
        CHECK(cstr == nullptr);

        // NUL at offset 0 (empty string) is also rejected.
        auto empty_str = e;
        empty_str[ref_pos + static_cast<size_t>(ref.attr_dataoffset)] = '\0';
        nc::base::BulkAttrBatch b3{empty_str.data(), empty_str.size(), 1};
        REQUIRE(b3.Next(entry));
        CHECK(entry.ReadStringRef(&cstr).empty());
        CHECK(cstr == nullptr);
    }
}

#undef PREFIX
