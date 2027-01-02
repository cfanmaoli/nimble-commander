// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace nc::base {

class Hash
{
public:
    enum Mode : uint8_t {
        Adler32,
        CRC32,
        SHA2_224,
        SHA2_256,
        SHA2_384,
        SHA2_512,
        XXH3_128,
    };

    Hash(Mode _mode);
    Hash(Mode _mode, uint64_t _seed);
    Hash(const Hash &) = delete;
    Hash &operator=(const Hash &) = delete;
    Hash(Hash &&) = delete;
    Hash &operator=(Hash &&) = delete;

    Hash &Feed(const void *_data, size_t _size);
    std::vector<uint8_t> Final();

    static std::string Hex(const std::vector<uint8_t> &_d);

private:
    struct alignas(64) StateStorage {
        uint8_t data[1024];
    };
    StateStorage m_Stuff;
    Mode m_Mode;
};

} // namespace nc::base
