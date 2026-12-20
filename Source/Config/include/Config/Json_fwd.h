// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <string_view>

namespace nc::config {

enum class Type : uint8_t {
    Null = 0,
    False = 1,
    True = 2,
    Object = 3,
    Array = 4,
    String = 5,
    Number = 6
};

inline constexpr Type kNullType = Type::Null;
inline constexpr Type kFalseType = Type::False;
inline constexpr Type kTrueType = Type::True;
inline constexpr Type kObjectType = Type::Object;
inline constexpr Type kArrayType = Type::Array;
inline constexpr Type kStringType = Type::String;
inline constexpr Type kNumberType = Type::Number;

class Value;
using Document = Value;

struct ParseResult;

Value MakeStandaloneString(std::string_view _str);
std::optional<bool> GetOptionalBoolFromObject(const Value &_value, const char *_name);
std::optional<int> GetOptionalIntFromObject(const Value &_value, const char *_name);
std::optional<const char *> GetOptionalStringFromObject(const Value &_value, const char *_name);

} // namespace nc::config
