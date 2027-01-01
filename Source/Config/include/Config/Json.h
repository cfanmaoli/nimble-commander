// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "Json_fwd.h"
#include <cassert>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

namespace nc::config {

class Value
{
public:
    struct Member;
    using Array = std::vector<Value>;
    using Object = std::vector<Member>;
    using ValueIterator = Array::iterator;
    using ConstValueIterator = Array::const_iterator;
    using MemberIterator = Object::iterator;
    using ConstMemberIterator = Object::const_iterator;

    Value() noexcept = default;
    explicit Value(Type _type);
    explicit Value(bool _value) noexcept;
    explicit Value(int _value) noexcept;
    explicit Value(unsigned int _value) noexcept;
    explicit Value(long _value) noexcept;
    explicit Value(unsigned long _value) noexcept;
    explicit Value(long long _value) noexcept;
    explicit Value(unsigned long long _value) noexcept;
    explicit Value(double _value) noexcept;
    explicit Value(const char *_value);
    Value(const char *_value, size_t _length);
    explicit Value(std::string_view _value);
    explicit Value(std::string _value) noexcept;
    Value(std::nullptr_t) = delete;

    Value(const Value &_rhs);
    Value(Value &&_rhs) noexcept;
    ~Value();

    Value &operator=(const Value &_rhs);
    Value &operator=(Value &&_rhs) noexcept;

    Value &CopyFrom(const Value &_rhs);

    [[nodiscard]] Type GetType() const noexcept;

    [[nodiscard]] bool IsNull() const noexcept;
    [[nodiscard]] bool IsBool() const noexcept;
    [[nodiscard]] bool IsFalse() const noexcept;
    [[nodiscard]] bool IsTrue() const noexcept;
    [[nodiscard]] bool IsObject() const noexcept;
    [[nodiscard]] bool IsArray() const noexcept;
    [[nodiscard]] bool IsString() const noexcept;
    [[nodiscard]] bool IsNumber() const noexcept;
    [[nodiscard]] bool IsInt() const noexcept;
    [[nodiscard]] bool IsUint() const noexcept;
    [[nodiscard]] bool IsInt64() const noexcept;
    [[nodiscard]] bool IsUint64() const noexcept;
    [[nodiscard]] bool IsDouble() const noexcept;

    [[nodiscard]] bool GetBool() const noexcept;
    [[nodiscard]] int GetInt() const noexcept;
    [[nodiscard]] unsigned int GetUint() const noexcept;
    [[nodiscard]] int64_t GetInt64() const noexcept;
    [[nodiscard]] uint64_t GetUint64() const noexcept;
    [[nodiscard]] double GetDouble() const noexcept;
    [[nodiscard]] const char *GetString() const noexcept;
    [[nodiscard]] size_t GetStringLength() const noexcept;
    [[nodiscard]] std::string_view StringView() const noexcept;

    // Array operations
    [[nodiscard]] size_t Size() const noexcept;
    [[nodiscard]] bool Empty() const noexcept;
    void Reserve(size_t _capacity);
    void Clear();
    Value &PushBack(Value _value);
    ValueIterator Begin() noexcept;
    ValueIterator End() noexcept;
    [[nodiscard]] ConstValueIterator Begin() const noexcept;
    [[nodiscard]] ConstValueIterator End() const noexcept;
    ValueIterator begin() noexcept { return Begin(); }
    ValueIterator end() noexcept { return End(); }
    [[nodiscard]] ConstValueIterator begin() const noexcept { return Begin(); }
    [[nodiscard]] ConstValueIterator end() const noexcept { return End(); }
    Value &GetArray() noexcept { return *this; }
    [[nodiscard]] const Value &GetArray() const noexcept { return *this; }
    Value &operator[](size_t _index);
    const Value &operator[](size_t _index) const;

    // Object operations
    [[nodiscard]] size_t MemberCount() const noexcept;
    [[nodiscard]] bool ObjectEmpty() const noexcept;
    void ReserveObject(size_t _capacity);
    [[nodiscard]] bool HasMember(std::string_view _name) const noexcept;
    [[nodiscard]] bool HasMember(const Value &_name) const noexcept;
    MemberIterator FindMember(std::string_view _name) noexcept;
    [[nodiscard]] ConstMemberIterator FindMember(std::string_view _name) const noexcept;
    MemberIterator FindMember(const Value &_name) noexcept;
    [[nodiscard]] ConstMemberIterator FindMember(const Value &_name) const noexcept;
    MemberIterator MemberBegin() noexcept;
    MemberIterator MemberEnd() noexcept;
    [[nodiscard]] ConstMemberIterator MemberBegin() const noexcept;
    [[nodiscard]] ConstMemberIterator MemberEnd() const noexcept;
    Value &AddMember(std::string_view _name, Value _value);
    Value &AddMember(Value _name, Value _value);
    bool RemoveMember(std::string_view _name);
    bool RemoveMember(const Value &_name);
    Value &operator[](std::string_view _name);
    const Value &operator[](std::string_view _name) const;
    Value &operator[](const Value &_name);
    const Value &operator[](const Value &_name) const;

    friend bool operator==(const Value &_lhs, const Value &_rhs) noexcept;
    friend bool operator!=(const Value &_lhs, const Value &_rhs) noexcept { return !(_lhs == _rhs); }
    friend bool operator==(const Value &_lhs, std::string_view _rhs) noexcept
    {
        return _lhs.IsString() && _lhs.StringView() == _rhs;
    }
    friend bool operator==(const Value &_lhs, const char *_rhs) noexcept
    {
        return _rhs != nullptr && _lhs.IsString() && _lhs.StringView() == _rhs;
    }

private:
    using Storage = std::variant<std::monostate,
                                 bool,
                                 int64_t,
                                 uint64_t,
                                 double,
                                 std::string,
                                 std::unique_ptr<Array>,
                                 std::unique_ptr<Object>>;
    Storage m_Data;
};

struct Value::Member {
    Value name;
    Value value;
    bool operator==(const Member &) const noexcept = default;
};

struct ParseResult {
    std::optional<Value> value;
    std::string error;
    size_t error_offset = 0;

    explicit operator bool() const noexcept { return value.has_value(); }
};

ParseResult ParseJSON(std::string_view _json, bool _allow_comments = true);
std::string SerializeJSON(const Value &_value, bool _pretty = false);

} // namespace nc::config
