// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <bit>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <utility>

namespace nc::viewer {

enum class HexByteCategory : uint8_t {
    Null = 0,
    PrintableASCII = 1,
    Control = 2,
    HighByte = 3
};

[[nodiscard]] HexByteCategory ClassifyHexByte(std::byte _b) noexcept;

struct HexInspectorValues {
    bool valid = false;
    uint8_t byte_value = 0;
    std::optional<uint8_t> u8;
    std::optional<int8_t> i8;
    std::optional<uint16_t> u16;
    std::optional<int16_t> i16;
    std::optional<uint32_t> u32;
    std::optional<int32_t> i32;
    std::optional<uint64_t> u64;
    std::optional<int64_t> i64;
    std::optional<float> f32;
    std::optional<double> f64;
    std::string binary;

    [[nodiscard]] bool operator==(const HexInspectorValues &_rhs) const noexcept
    {
        const auto same_opt_f32 = [](const std::optional<float> &_a, const std::optional<float> &_b) noexcept {
            if( _a.has_value() != _b.has_value() )
                return false;
            return !_a.has_value() || std::bit_cast<uint32_t>(*_a) == std::bit_cast<uint32_t>(*_b);
        };
        const auto same_opt_f64 = [](const std::optional<double> &_a, const std::optional<double> &_b) noexcept {
            if( _a.has_value() != _b.has_value() )
                return false;
            return !_a.has_value() || std::bit_cast<uint64_t>(*_a) == std::bit_cast<uint64_t>(*_b);
        };
        return valid == _rhs.valid && byte_value == _rhs.byte_value && u8 == _rhs.u8 && i8 == _rhs.i8 &&
               u16 == _rhs.u16 && i16 == _rhs.i16 && u32 == _rhs.u32 && i32 == _rhs.i32 && u64 == _rhs.u64 &&
               i64 == _rhs.i64 && same_opt_f32(f32, _rhs.f32) && same_opt_f64(f64, _rhs.f64) && binary == _rhs.binary;
    }
};

[[nodiscard]] HexInspectorValues DecodeHexInspectorValues(std::span<const std::byte> _bytes, bool _big_endian) noexcept;

[[nodiscard]] std::string FormatHexInspectorFloat(float _v);
[[nodiscard]] std::string FormatHexInspectorDouble(double _v);

[[nodiscard]] std::string FormatBytesAsHex(std::span<const std::byte> _bytes);
[[nodiscard]] std::string FormatBytesAsCompactHex(std::span<const std::byte> _bytes);
[[nodiscard]] std::string FormatBytesAsCArray(std::span<const std::byte> _bytes);
[[nodiscard]] std::string FormatOffsetHex(int64_t _offset, int _min_digits = 8);

[[nodiscard]] std::pair<int, int> FindSnippetWordRange(const char16_t *_chars, int _length, int _char_index) noexcept;

} // namespace nc::viewer
