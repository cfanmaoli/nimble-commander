// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UnitTests_main.h"
#include "Encodings.h"
#include <string_view>
#include <Cocoa/Cocoa.h>

#define PREFIX "Encodings "

TEST_CASE(PREFIX "InterpretUnicharsAsUTF8")
{
    { // converting $¢€𤭢 into UTF8
        uint16_t input[5] = {0x0024, 0x00A2, 0x20AC, 0xD852, 0xDF62};
        unsigned char output[32];
        size_t output_sz;

        unsigned char output_should_be[32] = {0x24, 0xC2, 0xA2, 0xE2, 0x82, 0xAC, 0xF0, 0xA4, 0xAD, 0xA2, 0x0};
        const size_t output_should_be_sz = std::string_view{reinterpret_cast<char *>(output_should_be)}.length();

        size_t input_eaten;

        nc::utility::InterpretUnicharsAsUTF8(input, 5, output, 32, output_sz, &input_eaten);
        CHECK(input_eaten == 5);
        CHECK(output_sz == output_should_be_sz);
        CHECK(std::string_view{reinterpret_cast<char *>(output)}.length() == output_should_be_sz);
        for( size_t i = 0; i < output_sz; ++i )
            CHECK(output[i] == output_should_be[i]);
    }

    { // using nsstring->utf16->utf8 == nsstring->utf comparison
        NSString *const input_ns = @"☕Hello world, Привет мир🌀😁🙀北京市🟔🜽𞸵𝄑𝁺🁰";
        const char *input_ns_utf8 = input_ns.UTF8String;
        uint16_t input[64];
        [input_ns getCharacters:input range:NSMakeRange(0, input_ns.length)];

        unsigned char output[128];
        size_t output_sz;
        size_t input_eaten;
        nc::utility::InterpretUnicharsAsUTF8(input, input_ns.length, output, 128, output_sz, &input_eaten);

        CHECK(input_eaten == input_ns.length);
        CHECK(output_sz == std::string_view{input_ns_utf8}.length());
        for( size_t i = 0; i < output_sz; ++i )
            CHECK(output[i] == static_cast<unsigned char>(input_ns_utf8[i]));
    }
}

TEST_CASE(PREFIX "InterpretUnicodeAsUTF8")
{
    { // using nsstring->utf32->utf8 == nsstring->utf comparison
        NSString *const input_ns = @"☕Hello world, Привет мир🌀😁🙀北京市🟔🜽𞸵𝄑𝁺🁰";
        const char *input_ns_utf8 = input_ns.UTF8String;
        uint32_t input[64];
        unsigned long input_sz;
        [input_ns getBytes:input
                 maxLength:sizeof(input)
                usedLength:&input_sz
                  encoding:NSUTF32LittleEndianStringEncoding
                   options:0
                     range:NSMakeRange(0, input_ns.length)
            remainingRange:nullptr];
        input_sz /= sizeof(uint32_t);

        unsigned char output[128];
        size_t output_sz;
        size_t input_eaten;
        nc::utility::InterpretUnicodeAsUTF8(input, input_sz, output, 128, output_sz, &input_eaten);
        CHECK(input_eaten == input_sz);
        CHECK(output_sz == std::string_view{input_ns_utf8}.length());
        for( size_t i = 0; i < output_sz; ++i )
            CHECK(output[i] == static_cast<unsigned char>(input_ns_utf8[i]));
    }
}

TEST_CASE(PREFIX "ScanUTF8ForValidSequenceLength")
{
    struct {
        size_t operator()(const char *s) noexcept
        {
            return nc::utility::ScanUTF8ForValidSequenceLength(reinterpret_cast<const unsigned char *>(s),
                                                               std::string_view(s).size());
        };
        size_t operator()(const char8_t *s) noexcept
        {
            return nc::utility::ScanUTF8ForValidSequenceLength(reinterpret_cast<const unsigned char *>(s),
                                                               std::u8string_view(s).size());
        };
    } len;
    CHECK(len("") == 0);
    CHECK(len("A") == 1);
    CHECK(len("AB") == 2);
    CHECK(len(u8"Ф") == 2);
    CHECK(len(u8"☕") == 3);
    CHECK(len(u8"🙀") == 4);
    CHECK(len(u8"🙀a") == 5);
    CHECK(len(u8"🙀a☕") == 8);
    CHECK(len("\xd0") == 0);
    CHECK(len("\xd0z") == 0);
    CHECK(len("\xf0\x9f\x99z") == 0);
    CHECK(len("x\xf0\x9f\x99z") == 1);
}

namespace {

void ScalarReferenceInterpretUTF8AsIndexedUTF16(const unsigned char *_input,
                                                size_t _input_size,
                                                unsigned short *_output_buf,
                                                uint32_t *_indexes_buf,
                                                size_t *_output_sz,
                                                unsigned short _bad_symb)
{
    const unsigned char *end = _input + _input_size;
    const unsigned char *start = _input;
    size_t total = 0;

    while( _input < end ) {
        unsigned char current = *_input;
        int sz = 0;
        if( (current & 0x80) == 0 )
            sz = 1;
        else if( (current & 0xE0) == 0xC0 )
            sz = 2;
        else if( (current & 0xF0) == 0xE0 )
            sz = 3;
        else if( (current & 0xF8) == 0xF0 )
            sz = 4;
        else {
            *_output_buf++ = _bad_symb;
            *_indexes_buf++ = static_cast<uint32_t>(_input - start);
            ++_input;
            ++total;
            continue;
        }

        if( sz == 1 ) {
            *_output_buf++ = current;
            *_indexes_buf++ = static_cast<uint32_t>(_input - start);
            ++_input;
            ++total;
            continue;
        }

        bool bad = false;
        for( int i = 1; i < sz; ++i ) {
            if( _input + i == end ) {
                for( int z = 0; z < i; ++z ) {
                    *_output_buf++ = _bad_symb;
                    *_indexes_buf++ = static_cast<uint32_t>(_input - start);
                    ++_input;
                    ++total;
                }
                bad = true;
                break;
            }
            if( (_input[i] & 0xC0) != 0x80 ) {
                *_output_buf++ = _bad_symb;
                *_indexes_buf++ = static_cast<uint32_t>(_input - start);
                ++_input;
                ++total;
                bad = true;
                break;
            }
        }
        if( bad )
            continue;

        if( sz == 2 ) {
            *_output_buf++ = static_cast<unsigned short>(((_input[0] & 0x1F) << 6) | (_input[1] & 0x3F));
            *_indexes_buf++ = static_cast<uint32_t>(_input - start);
            ++total;
            _input += 2;
        }
        else if( sz == 3 ) {
            *_output_buf++ = static_cast<unsigned short>(((_input[0] & 0x0F) << 12) | ((_input[1] & 0x3F) << 6) |
                                                         (_input[2] & 0x3F));
            *_indexes_buf++ = static_cast<uint32_t>(_input - start);
            ++total;
            _input += 3;
        }
        else {
            const uint32_t out =
                (static_cast<uint32_t>(_input[0] & 0x07) << 18) | (static_cast<uint32_t>(_input[1] & 0x3F) << 12) |
                (static_cast<uint32_t>(_input[2] & 0x3F) << 6) | static_cast<uint32_t>(_input[3] & 0x3F);
            if( out < 0x10000 || (out >= 0x30000U && out < 0xE0000U) ) {
                *_output_buf++ = _bad_symb;
                *_indexes_buf++ = static_cast<uint32_t>(_input - start);
                total += 1;
            }
            else {
                *_output_buf++ = static_cast<unsigned short>(0xD800 + ((out - 0x010000) >> 10));
                *_output_buf++ = static_cast<unsigned short>(0xDC00 + ((out - 0x010000) & 0x3FF));
                *_indexes_buf++ = static_cast<uint32_t>(_input - start);
                *_indexes_buf++ = static_cast<uint32_t>(_input - start);
                total += 2;
            }
            _input += 4;
        }
    }
    *_output_sz = total;
}

void VerifyIndexedUTF16MatchesScalar(std::string_view _bytes)
{
    constexpr unsigned short kBad = 0xFFFD;
    const size_t cap = _bytes.size() + 1;
    std::vector<unsigned short> got_out(cap, 0xAAAA);
    std::vector<uint32_t> got_idx(cap, 0xDEADBEEFU);
    size_t got_sz = 0;

    std::vector<unsigned short> ref_out(cap, 0xAAAA);
    std::vector<uint32_t> ref_idx(cap, 0xDEADBEEFU);
    size_t ref_sz = 0;

    const auto *const ptr = reinterpret_cast<const unsigned char *>(_bytes.data());
    nc::utility::InterpretUTF8BufferAsIndexedUTF16(ptr, _bytes.size(), got_out.data(), got_idx.data(), &got_sz, kBad);
    ScalarReferenceInterpretUTF8AsIndexedUTF16(ptr, _bytes.size(), ref_out.data(), ref_idx.data(), &ref_sz, kBad);

    REQUIRE(got_sz == ref_sz);
    for( size_t i = 0; i < ref_sz; ++i ) {
        CHECK(got_out[i] == ref_out[i]);
        CHECK(got_idx[i] == ref_idx[i]);
    }
}

} // namespace

TEST_CASE(PREFIX "InterpretUTF8BufferAsIndexedUTF16 - ASCII, mixed UTF-8, unaligned, and malformed")
{
    // Empty and short/exact-boundary ASCII buffers (0..65 bytes)
    for( size_t len = 0; len <= 65; ++len ) {
        std::string s(len, '\0');
        for( size_t i = 0; i < len; ++i )
            s[i] = static_cast<char>(i & 0x7F);
        VerifyIndexedUTF16MatchesScalar(s);
    }

    // Long pure-ASCII buffer at every unaligned start offset 0..15
    std::string long_ascii(1050, '\0');
    for( size_t i = 0; i < long_ascii.size(); ++i )
        long_ascii[i] = static_cast<char>(' ' + (i % 95));
    for( size_t offset = 0; offset < 16; ++offset )
        VerifyIndexedUTF16MatchesScalar(std::string_view{long_ascii}.substr(offset, 1025));

    // Mixed ASCII + 2-byte + 3-byte + 4-byte UTF-8 across every modulo-16 alignment
    const std::string mixed_piece =
        reinterpret_cast<const char *>(u8"0123456789ABCDEFПривет☕🙀北京市abcdef0123456789ABCDEF");
    for( size_t pad = 0; pad < 16; ++pad )
        VerifyIndexedUTF16MatchesScalar(std::string(pad, 'a') + mixed_piece);

    // Malformed sequences: lone continuation, invalid lead, truncated sequences, bad continuation mid-seq,
    // overlong 4-byte (< 0x10000), unassigned plane (0x30000..0xDFFFF)
    const std::string malformed_cases[] = {
        std::string(17, 'x') + "\x80" + std::string(17, 'y'),
        std::string(16, 'x') + "\xFF\xFE\xC0" + std::string(18, 'z'),
        std::string(20, 'a') + "\xD0",         // truncated 2-byte at end
        std::string(20, 'a') + "\xE2\x82",     // truncated 3-byte at end
        std::string(20, 'a') + "\xF0\x9F\x99", // truncated 4-byte at end
        std::string(15, 'a') + "\xE2\x82z" + std::string(24, 'b'),
        std::string(16, 'a') + "\xF0\x80\x80\x80" + std::string(20, 'b'), // overlong 4-byte
        std::string(16, 'a') + "\xF1\x80\x80\x80" + std::string(20, 'b'), // unassigned U+40000
    };
    for( const auto &tc : malformed_cases )
        VerifyIndexedUTF16MatchesScalar(tc);
}

#undef PREFIX
