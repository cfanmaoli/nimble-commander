// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/Hash.h>
#include <CommonCrypto/CommonDigest.h>
#define XXH_STATIC_LINKING_ONLY
#include <xxhash.h>
#include <cassert>
#include <cstring>
#include <stdexcept>
#include <zlib.h>

namespace nc::base {

Hash::Hash(Mode _mode) : m_Mode(_mode)
{
    static_assert(sizeof(CC_SHA256_CTX) <= sizeof(m_Stuff.data));
    static_assert(sizeof(CC_SHA512_CTX) <= sizeof(m_Stuff.data));
    static_assert(sizeof(XXH3_state_t) <= sizeof(m_Stuff.data));
    static_assert(alignof(StateStorage) >= alignof(XXH3_state_t));

    switch( m_Mode ) {
        case SHA2_224:
            CC_SHA224_Init(reinterpret_cast<CC_SHA256_CTX *>(m_Stuff.data));
            break;
        case SHA2_256:
            CC_SHA256_Init(reinterpret_cast<CC_SHA256_CTX *>(m_Stuff.data));
            break;
        case SHA2_384:
            CC_SHA384_Init(reinterpret_cast<CC_SHA512_CTX *>(m_Stuff.data));
            break;
        case SHA2_512:
            CC_SHA512_Init(reinterpret_cast<CC_SHA512_CTX *>(m_Stuff.data));
            break;
        case Adler32:
            *reinterpret_cast<uint32_t *>(m_Stuff.data) = static_cast<uint32_t>(adler32(0, nullptr, 0));
            break;
        case CRC32:
            *reinterpret_cast<uint32_t *>(m_Stuff.data) = static_cast<uint32_t>(crc32(0, nullptr, 0));
            break;
        case XXH3_128: {
            auto *const state = reinterpret_cast<XXH3_state_t *>(m_Stuff.data);
            std::memset(state, 0, sizeof(*state));
            const XXH_errorcode rc = XXH3_128bits_reset(state);
            assert(rc == XXH_OK);
            static_cast<void>(rc);
            break;
        }
        default:
            assert(0);
    }
}

Hash::Hash(Mode _mode, uint64_t _seed) : m_Mode(_mode)
{
    if( m_Mode != XXH3_128 )
        throw std::invalid_argument("Hash: custom seed is only supported for XXH3_128");

    auto *const state = reinterpret_cast<XXH3_state_t *>(m_Stuff.data);
    std::memset(state, 0, sizeof(*state));
    const XXH_errorcode rc = XXH3_128bits_reset_withSeed(state, _seed);
    assert(rc == XXH_OK);
    static_cast<void>(rc);
}

Hash &Hash::Feed(const void *_data, size_t _size)
{
    if( m_Mode == XXH3_128 ) {
        auto *const state = reinterpret_cast<XXH3_state_t *>(m_Stuff.data);
        const XXH_errorcode rc = XXH3_128bits_update(state, _data, _size);
        assert(rc == XXH_OK);
        static_cast<void>(rc);
        return *this;
    }

    const auto usize = static_cast<unsigned>(_size);
    switch( m_Mode ) {
        case SHA2_224:
            CC_SHA224_Update(reinterpret_cast<CC_SHA256_CTX *>(m_Stuff.data), _data, usize);
            break;
        case SHA2_256:
            CC_SHA256_Update(reinterpret_cast<CC_SHA256_CTX *>(m_Stuff.data), _data, usize);
            break;
        case SHA2_384:
            CC_SHA384_Update(reinterpret_cast<CC_SHA512_CTX *>(m_Stuff.data), _data, usize);
            break;
        case SHA2_512:
            CC_SHA512_Update(reinterpret_cast<CC_SHA512_CTX *>(m_Stuff.data), _data, usize);
            break;
        case Adler32:
            *reinterpret_cast<uint32_t *>(m_Stuff.data) = static_cast<uint32_t>(adler32(
                *reinterpret_cast<uint32_t *>(m_Stuff.data), reinterpret_cast<const unsigned char *>(_data), usize));
            break;
        case CRC32:
            *reinterpret_cast<uint32_t *>(m_Stuff.data) = static_cast<uint32_t>(crc32(
                *reinterpret_cast<uint32_t *>(m_Stuff.data), reinterpret_cast<const unsigned char *>(_data), usize));
            break;
        case XXH3_128:
            break;
        default:
            assert(0);
    }
    return *this;
}

std::vector<uint8_t> Hash::Final()
{
    switch( m_Mode ) {
        case SHA2_224: {
            std::vector<uint8_t> r(CC_SHA224_DIGEST_LENGTH);
            CC_SHA224_Final(r.data(), reinterpret_cast<CC_SHA256_CTX *>(m_Stuff.data));
            return r;
        }
        case SHA2_256: {
            std::vector<uint8_t> r(CC_SHA256_DIGEST_LENGTH);
            CC_SHA256_Final(r.data(), reinterpret_cast<CC_SHA256_CTX *>(m_Stuff.data));
            return r;
        }
        case SHA2_384: {
            std::vector<uint8_t> r(CC_SHA384_DIGEST_LENGTH);
            CC_SHA384_Final(r.data(), reinterpret_cast<CC_SHA512_CTX *>(m_Stuff.data));
            return r;
        }
        case SHA2_512: {
            std::vector<uint8_t> r(CC_SHA512_DIGEST_LENGTH);
            CC_SHA512_Final(r.data(), reinterpret_cast<CC_SHA512_CTX *>(m_Stuff.data));
            return r;
        }
        case Adler32:
        case CRC32:
            return std::vector<uint8_t>{m_Stuff.data[3], m_Stuff.data[2], m_Stuff.data[1], m_Stuff.data[0]};
        case XXH3_128: {
            const XXH128_hash_t digest = XXH3_128bits_digest(reinterpret_cast<const XXH3_state_t *>(m_Stuff.data));
            XXH128_canonical_t canonical{};
            XXH128_canonicalFromHash(&canonical, digest);
            return std::vector<uint8_t>(canonical.digest, canonical.digest + sizeof(canonical.digest));
        }
        default:
            assert(0);
    }
    return {};
}

std::string Hash::Hex(const std::vector<uint8_t> &_d)
{
    static const char c[] = {'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'};
    std::string r;
    r.reserve(_d.size() * 2);
    for( const auto i : _d ) {
        r += c[(i & 0xF0) >> 4];
        r += c[i & 0x0F];
    }
    return r;
}

} // namespace nc::base
