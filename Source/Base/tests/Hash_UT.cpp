// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Hash.h"
#include "UnitTests_main.h"
#include <algorithm>
#include <stdexcept>
#include <xxhash.h>

#define PREFIX "Hash "

TEST_CASE(PREFIX "check the hash results")
{
    using nc::base::Hash;
    const std::string d = "6Bwbu8HbVqF*GPNL$BR[Jh4Nk)$!afU#w6[erC4yYX2&$]"
                          "VUzGjsaQ6M#%ZdJk${VbsWw_!F^NMnfDCC5A=5bPNf(#*"
                          "HKYmu8NJd4qdAM[+a)4--J*mj#x7SriKU=sH6";

    CHECK(Hash::Hex(Hash(Hash::SHA2_224).Feed(d.c_str(), d.size()).Final()) ==
          "c5023cbfc38ddaa4c599cde471a9f1a6a7c8ff6192c0d560e4a7b188");
    CHECK(Hash::Hex(Hash(Hash::SHA2_256).Feed(d.c_str(), d.size()).Final()) ==
          "4a84ea5c9de9d3acf289151bbd8a2db3b8b3ec0f695bba23d7dc62601c02725f");
    CHECK(Hash::Hex(Hash(Hash::SHA2_384).Feed(d.c_str(), d.size()).Final()) ==
          "cfe5069434e541cf8fdc6076ef1850875d6407c0043d4bb687579cd52d7f13c489095a"
          "120dddd4d279aaefa941f3d34f");
    CHECK(Hash::Hex(Hash(Hash::SHA2_512).Feed(d.c_str(), d.size()).Final()) ==
          "5e648bcc3fc9ebd87128a9272167af99a12df927d2dbc1547674827a7a91ccafe61a4d"
          "fa92e209b41b98dbe2bd204f049bd3730496b4"
          "680aaf6d362a73f9c677");
    CHECK(Hash::Hex(Hash(Hash::Adler32).Feed(d.c_str(), d.size()).Final()) == "e3d9270a");
    CHECK(Hash::Hex(Hash(Hash::CRC32).Feed(d.c_str(), d.size()).Final()) == "d3ec3da8");
}

TEST_CASE(PREFIX "XXH3_128 official vectors, chunked streaming, and seeding")
{
    using nc::base::Hash;

    // Official xxHash v0.8.4 empty-input test vectors (canonical big-endian hex).
    CHECK(Hash::Hex(Hash(Hash::XXH3_128).Final()) == "99aa06d3014798d86001c324468d497f");
    CHECK(Hash::Hex(Hash(Hash::XXH3_128, 0).Final()) == "99aa06d3014798d86001c324468d497f");
    CHECK(Hash::Hex(Hash(Hash::XXH3_128, 0x9E3779B185EBCA8DULL).Final()) == "00feaa732a3ce25ea986dfc5d7605bfe");

    const auto one_shot = [](const std::vector<uint8_t> &_data, uint64_t _seed) {
        const XXH128_hash_t h = XXH3_128bits_withSeed(_data.data(), _data.size(), _seed);
        XXH128_canonical_t canonical{};
        XXH128_canonicalFromHash(&canonical, h);
        return std::vector<uint8_t>(canonical.digest, canonical.digest + sizeof(canonical.digest));
    };

    // Exercise every XXH3 internal length regime (0, 1..16, 17..128, 129..240, >240 NEON loop).
    const size_t lengths[] = {0, 1, 7, 16, 17, 128, 129, 240, 241, 1024, 65537};
    const uint64_t seeds[] = {0ULL, 0x9E3779B185EBCA8DULL, 0xDEADBEEFCAFEBABEULL};

    for( const size_t len : lengths ) {
        std::vector<uint8_t> payload(len);
        for( size_t i = 0; i != len; ++i )
            payload[i] = static_cast<uint8_t>((i * 131 + 17) & 0xFF);

        for( const uint64_t seed : seeds ) {
            const auto expected = one_shot(payload, seed);
            REQUIRE(expected.size() == 16);

            // Single-shot Feed matches one-shot XXH3_128bits_withSeed.
            if( seed == 0 )
                CHECK(Hash(Hash::XXH3_128).Feed(payload.data(), payload.size()).Final() == expected);
            CHECK(Hash(Hash::XXH3_128, seed).Feed(payload.data(), payload.size()).Final() == expected);

            // Chunked streaming Feed across irregular boundaries matches identical digest.
            Hash chunked(Hash::XXH3_128, seed);
            size_t offset = 0;
            size_t step = 1;
            while( offset < payload.size() ) {
                const size_t n = std::min(step, payload.size() - offset);
                chunked.Feed(payload.data() + offset, n);
                offset += n;
                step = (step * 7 + 3) % 4099 + 1;
            }
            CHECK(chunked.Final() == expected);
        }

        // Different seeds produce different digests.
        CHECK(Hash(Hash::XXH3_128, seeds[0]).Feed(payload.data(), payload.size()).Final() !=
              Hash(Hash::XXH3_128, seeds[1]).Feed(payload.data(), payload.size()).Final());
    }

    // Single-bit flip in large buffer is detected.
    std::vector<uint8_t> buf(1024uz * 64, 0x5A);
    const auto orig = Hash(Hash::XXH3_128, 0x123456789ABCDEF0ULL).Feed(buf.data(), buf.size()).Final();
    buf[buf.size() / 2] ^= 0x01;
    const auto flipped = Hash(Hash::XXH3_128, 0x123456789ABCDEF0ULL).Feed(buf.data(), buf.size()).Final();
    CHECK(orig != flipped);

    // Custom seed on non-XXH3 modes throws.
    CHECK_THROWS_AS(Hash(Hash::SHA2_256, 42), std::invalid_argument);
}

#undef PREFIX
