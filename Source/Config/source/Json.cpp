// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Json.h"
#include <ankerl/unordered_dense.h>
#include <yyjson.h>
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>

namespace nc::config {

namespace {

[[clang::no_destroy]] const Value g_NullValue;
[[clang::no_destroy]] const Value::Array g_EmptyArray;
[[clang::no_destroy]] const Value::Object g_EmptyObject;

Value FromYYJson(yyjson_val *_val)
{
    if( _val == nullptr )
        return Value{};

    switch( yyjson_get_type(_val) ) {
        case YYJSON_TYPE_NULL:
            return Value{};
        case YYJSON_TYPE_BOOL:
            return Value{yyjson_get_bool(_val)};
        case YYJSON_TYPE_NUM: {
            switch( yyjson_get_subtype(_val) ) {
                case YYJSON_SUBTYPE_UINT:
                    return Value{static_cast<unsigned long long>(yyjson_get_uint(_val))};
                case YYJSON_SUBTYPE_SINT:
                    return Value{static_cast<long long>(yyjson_get_sint(_val))};
                case YYJSON_SUBTYPE_REAL:
                default:
                    return Value{yyjson_get_real(_val)};
            }
        }
        case YYJSON_TYPE_STR: {
            const char *const str = yyjson_get_str(_val);
            const size_t len = yyjson_get_len(_val);
            return Value{str ? str : "", len};
        }
        case YYJSON_TYPE_ARR: {
            Value arr{kArrayType};
            arr.Reserve(yyjson_arr_size(_val));
            yyjson_arr_iter iter;
            yyjson_arr_iter_init(_val, &iter);
            while( yyjson_val *const elem = yyjson_arr_iter_next(&iter) )
                arr.PushBack(FromYYJson(elem));
            return arr;
        }
        case YYJSON_TYPE_OBJ: {
            Value obj{kObjectType};
            obj.ReserveObject(yyjson_obj_size(_val));
            yyjson_obj_iter iter;
            yyjson_obj_iter_init(_val, &iter);
            while( yyjson_val *const key = yyjson_obj_iter_next(&iter) ) {
                yyjson_val *const val = yyjson_obj_iter_get_val(key);
                const char *const key_str = yyjson_get_str(key);
                const size_t key_len = yyjson_get_len(key);
                obj.AddMember(std::string_view{key_str ? key_str : "", key_len}, FromYYJson(val));
            }
            return obj;
        }
        default:
            return Value{};
    }
}

yyjson_mut_val *ToYYJson(yyjson_mut_doc *_doc, const Value &_val)
{
    switch( _val.GetType() ) {
        case Type::Null:
            return yyjson_mut_null(_doc);
        case Type::False:
            return yyjson_mut_bool(_doc, false);
        case Type::True:
            return yyjson_mut_bool(_doc, true);
        case Type::Number:
            if( _val.IsDouble() )
                return yyjson_mut_real(_doc, _val.GetDouble());
            if( _val.IsInt64() )
                return yyjson_mut_sint(_doc, _val.GetInt64());
            return yyjson_mut_uint(_doc, _val.GetUint64());
        case Type::String:
            return yyjson_mut_strncpy(_doc, _val.GetString(), _val.GetStringLength());
        case Type::Array: {
            yyjson_mut_val *const arr = yyjson_mut_arr(_doc);
            for( auto it = _val.Begin(), e = _val.End(); it != e; ++it )
                yyjson_mut_arr_append(arr, ToYYJson(_doc, *it));
            return arr;
        }
        case Type::Object: {
            yyjson_mut_val *const obj = yyjson_mut_obj(_doc);
            for( auto it = _val.MemberBegin(), e = _val.MemberEnd(); it != e; ++it ) {
                yyjson_mut_val *const k = yyjson_mut_strncpy(_doc, it->name.GetString(), it->name.GetStringLength());
                yyjson_mut_val *const v = ToYYJson(_doc, it->value);
                yyjson_mut_obj_add(obj, k, v);
            }
            return obj;
        }
    }
    return yyjson_mut_null(_doc);
}

bool NumericEquals(const Value &_lhs, const Value &_rhs) noexcept
{
    if( !_lhs.IsDouble() && !_rhs.IsDouble() ) {
        if( _lhs.IsInt64() && _rhs.IsInt64() )
            return _lhs.GetInt64() == _rhs.GetInt64();
        if( _lhs.IsUint64() && _rhs.IsUint64() )
            return _lhs.GetUint64() == _rhs.GetUint64();
        return false;
    }
    return _lhs.GetDouble() == _rhs.GetDouble();
}

} // namespace

Value::Value(const Type _type)
{
    switch( _type ) {
        case Type::Null:
            m_Data.emplace<std::monostate>();
            break;
        case Type::False:
            m_Data.emplace<bool>(false);
            break;
        case Type::True:
            m_Data.emplace<bool>(true);
            break;
        case Type::Object:
            m_Data.emplace<std::unique_ptr<Object>>(std::make_unique<Object>());
            break;
        case Type::Array:
            m_Data.emplace<std::unique_ptr<Array>>(std::make_unique<Array>());
            break;
        case Type::String:
            m_Data.emplace<std::string>();
            break;
        case Type::Number:
            m_Data.emplace<int64_t>(0);
            break;
    }
}

Value::Value(const bool _value) noexcept : m_Data(_value)
{
}

Value::Value(const int _value) noexcept : m_Data(static_cast<int64_t>(_value))
{
}

Value::Value(const unsigned int _value) noexcept : m_Data(static_cast<uint64_t>(_value))
{
}

Value::Value(const long _value) noexcept : m_Data(static_cast<int64_t>(_value))
{
}

Value::Value(const unsigned long _value) noexcept : m_Data(static_cast<uint64_t>(_value))
{
}

Value::Value(const long long _value) noexcept : m_Data(static_cast<int64_t>(_value))
{
}

Value::Value(const unsigned long long _value) noexcept : m_Data(static_cast<uint64_t>(_value))
{
}

Value::Value(const double _value) noexcept : m_Data(_value)
{
}

Value::Value(const char *_value) : m_Data(std::string{_value ? _value : ""})
{
}

Value::Value(const char *_value, const size_t _length) : m_Data(std::string{_value ? _value : "", _value ? _length : 0})
{
}

Value::Value(const std::string_view _value) : m_Data(std::string{_value})
{
}

Value::Value(std::string _value) noexcept : m_Data(std::move(_value))
{
}

Value::Value(const Value &_rhs)
{
    CopyFrom(_rhs);
}

Value::Value(Value &&_rhs) noexcept = default;

Value::~Value() = default;

Value &Value::operator=(const Value &_rhs)
{
    if( this != &_rhs )
        CopyFrom(_rhs);
    return *this;
}

Value &Value::operator=(Value &&_rhs) noexcept = default;

Value &Value::CopyFrom(const Value &_rhs)
{
    if( this == &_rhs )
        return *this;

    if( std::holds_alternative<std::monostate>(_rhs.m_Data) )
        m_Data.emplace<std::monostate>();
    else if( const auto *const b = std::get_if<bool>(&_rhs.m_Data) )
        m_Data.emplace<bool>(*b);
    else if( const auto *const i = std::get_if<int64_t>(&_rhs.m_Data) )
        m_Data.emplace<int64_t>(*i);
    else if( const auto *const u = std::get_if<uint64_t>(&_rhs.m_Data) )
        m_Data.emplace<uint64_t>(*u);
    else if( const auto *const d = std::get_if<double>(&_rhs.m_Data) )
        m_Data.emplace<double>(*d);
    else if( const auto *const s = std::get_if<std::string>(&_rhs.m_Data) )
        m_Data.emplace<std::string>(*s);
    else if( const auto *const a = std::get_if<std::unique_ptr<Array>>(&_rhs.m_Data) ) {
        m_Data.emplace<std::unique_ptr<Array>>(std::make_unique<Array>());
        Reserve((*a)->size());
        auto &dst = *std::get<std::unique_ptr<Array>>(m_Data);
        for( const auto &elem : **a )
            dst.emplace_back(elem);
    }
    else if( const auto *const o = std::get_if<std::unique_ptr<Object>>(&_rhs.m_Data) ) {
        m_Data.emplace<std::unique_ptr<Object>>(std::make_unique<Object>());
        ReserveObject((*o)->size());
        auto &dst = *std::get<std::unique_ptr<Object>>(m_Data);
        for( const auto &member : **o )
            dst.emplace_back(member);
    }

    return *this;
}

Type Value::GetType() const noexcept
{
    if( std::holds_alternative<std::monostate>(m_Data) )
        return Type::Null;
    if( const auto *const b = std::get_if<bool>(&m_Data) )
        return *b ? Type::True : Type::False;
    if( std::holds_alternative<int64_t>(m_Data) || std::holds_alternative<uint64_t>(m_Data) ||
        std::holds_alternative<double>(m_Data) )
        return Type::Number;
    if( std::holds_alternative<std::string>(m_Data) )
        return Type::String;
    if( std::holds_alternative<std::unique_ptr<Array>>(m_Data) )
        return Type::Array;
    return Type::Object;
}

bool Value::IsNull() const noexcept
{
    return std::holds_alternative<std::monostate>(m_Data);
}

bool Value::IsBool() const noexcept
{
    return std::holds_alternative<bool>(m_Data);
}

bool Value::IsFalse() const noexcept
{
    const auto *const b = std::get_if<bool>(&m_Data);
    return b != nullptr && !*b;
}

bool Value::IsTrue() const noexcept
{
    const auto *const b = std::get_if<bool>(&m_Data);
    return b != nullptr && *b;
}

bool Value::IsObject() const noexcept
{
    return std::holds_alternative<std::unique_ptr<Object>>(m_Data);
}

bool Value::IsArray() const noexcept
{
    return std::holds_alternative<std::unique_ptr<Array>>(m_Data);
}

bool Value::IsString() const noexcept
{
    return std::holds_alternative<std::string>(m_Data);
}

bool Value::IsNumber() const noexcept
{
    return std::holds_alternative<int64_t>(m_Data) || std::holds_alternative<uint64_t>(m_Data) ||
           std::holds_alternative<double>(m_Data);
}

bool Value::IsInt() const noexcept
{
    if( const auto *const i = std::get_if<int64_t>(&m_Data) )
        return *i >= std::numeric_limits<int>::min() && *i <= std::numeric_limits<int>::max();
    if( const auto *const u = std::get_if<uint64_t>(&m_Data) )
        return *u <= static_cast<uint64_t>(std::numeric_limits<int>::max());
    return false;
}

bool Value::IsUint() const noexcept
{
    if( const auto *const i = std::get_if<int64_t>(&m_Data) )
        return *i >= 0 && *i <= static_cast<int64_t>(std::numeric_limits<unsigned int>::max());
    if( const auto *const u = std::get_if<uint64_t>(&m_Data) )
        return *u <= std::numeric_limits<unsigned int>::max();
    return false;
}

bool Value::IsInt64() const noexcept
{
    if( std::holds_alternative<int64_t>(m_Data) )
        return true;
    if( const auto *const u = std::get_if<uint64_t>(&m_Data) )
        return *u <= static_cast<uint64_t>(std::numeric_limits<int64_t>::max());
    return false;
}

bool Value::IsUint64() const noexcept
{
    if( std::holds_alternative<uint64_t>(m_Data) )
        return true;
    if( const auto *const i = std::get_if<int64_t>(&m_Data) )
        return *i >= 0;
    return false;
}

bool Value::IsDouble() const noexcept
{
    return std::holds_alternative<double>(m_Data);
}

bool Value::GetBool() const noexcept
{
    const auto *const b = std::get_if<bool>(&m_Data);
    assert(b != nullptr);
    return b ? *b : false;
}

int Value::GetInt() const noexcept
{
    if( const auto *const i = std::get_if<int64_t>(&m_Data) )
        return static_cast<int>(*i);
    if( const auto *const u = std::get_if<uint64_t>(&m_Data) )
        return static_cast<int>(*u);
    if( const auto *const d = std::get_if<double>(&m_Data) )
        return static_cast<int>(*d);
    assert(false);
    return 0;
}

unsigned int Value::GetUint() const noexcept
{
    if( const auto *const i = std::get_if<int64_t>(&m_Data) )
        return static_cast<unsigned int>(*i);
    if( const auto *const u = std::get_if<uint64_t>(&m_Data) )
        return static_cast<unsigned int>(*u);
    if( const auto *const d = std::get_if<double>(&m_Data) )
        return static_cast<unsigned int>(*d);
    assert(false);
    return 0;
}

int64_t Value::GetInt64() const noexcept
{
    if( const auto *const i = std::get_if<int64_t>(&m_Data) )
        return *i;
    if( const auto *const u = std::get_if<uint64_t>(&m_Data) )
        return static_cast<int64_t>(*u);
    if( const auto *const d = std::get_if<double>(&m_Data) )
        return static_cast<int64_t>(*d);
    assert(false);
    return 0;
}

uint64_t Value::GetUint64() const noexcept
{
    if( const auto *const u = std::get_if<uint64_t>(&m_Data) )
        return *u;
    if( const auto *const i = std::get_if<int64_t>(&m_Data) )
        return static_cast<uint64_t>(*i);
    if( const auto *const d = std::get_if<double>(&m_Data) )
        return static_cast<uint64_t>(*d);
    assert(false);
    return 0;
}

double Value::GetDouble() const noexcept
{
    if( const auto *const d = std::get_if<double>(&m_Data) )
        return *d;
    if( const auto *const i = std::get_if<int64_t>(&m_Data) )
        return static_cast<double>(*i);
    if( const auto *const u = std::get_if<uint64_t>(&m_Data) )
        return static_cast<double>(*u);
    assert(false);
    return 0.;
}

const char *Value::GetString() const noexcept
{
    const auto *const s = std::get_if<std::string>(&m_Data);
    assert(s != nullptr);
    return s ? s->c_str() : "";
}

size_t Value::GetStringLength() const noexcept
{
    const auto *const s = std::get_if<std::string>(&m_Data);
    assert(s != nullptr);
    return s ? s->size() : 0;
}

std::string_view Value::StringView() const noexcept
{
    const auto *const s = std::get_if<std::string>(&m_Data);
    assert(s != nullptr);
    return s ? std::string_view{*s} : std::string_view{};
}

size_t Value::Size() const noexcept
{
    const auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    assert(a != nullptr);
    return a ? (*a)->size() : 0;
}

bool Value::Empty() const noexcept
{
    const auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    assert(a != nullptr);
    return a ? (*a)->empty() : true;
}

void Value::Reserve(const size_t _capacity)
{
    auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    assert(a != nullptr);
    if( a )
        (*a)->reserve(_capacity);
}

void Value::Clear()
{
    if( auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data) )
        (*a)->clear();
    else if( auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data) )
        (*o)->clear();
}

Value &Value::PushBack(Value _value)
{
    auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    assert(a != nullptr);
    (*a)->emplace_back(std::move(_value));
    return *this;
}

Value::ValueIterator Value::Begin() noexcept
{
    auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    assert(a != nullptr);
    return (*a)->begin();
}

Value::ValueIterator Value::End() noexcept
{
    auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    assert(a != nullptr);
    return (*a)->end();
}

Value::ConstValueIterator Value::Begin() const noexcept
{
    const auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    return a ? (*a)->begin() : g_EmptyArray.begin();
}

Value::ConstValueIterator Value::End() const noexcept
{
    const auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    return a ? (*a)->end() : g_EmptyArray.end();
}

Value &Value::operator[](const size_t _index)
{
    auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    assert(a != nullptr && _index < (*a)->size());
    return (**a)[_index];
}

const Value &Value::operator[](const size_t _index) const
{
    const auto *const a = std::get_if<std::unique_ptr<Array>>(&m_Data);
    assert(a != nullptr && _index < (*a)->size());
    return (**a)[_index];
}

size_t Value::MemberCount() const noexcept
{
    const auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    assert(o != nullptr);
    return o ? (*o)->size() : 0;
}

bool Value::ObjectEmpty() const noexcept
{
    const auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    assert(o != nullptr);
    return o ? (*o)->empty() : true;
}

void Value::ReserveObject(const size_t _capacity)
{
    auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    assert(o != nullptr);
    if( o )
        (*o)->reserve(_capacity);
}

bool Value::HasMember(const std::string_view _name) const noexcept
{
    return FindMember(_name) != MemberEnd();
}

bool Value::HasMember(const Value &_name) const noexcept
{
    return _name.IsString() && HasMember(_name.StringView());
}

Value::MemberIterator Value::FindMember(const std::string_view _name) noexcept
{
    auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    assert(o != nullptr);
    return std::ranges::find_if(**o, [_name](const Member &_m) { return _m.name.StringView() == _name; });
}

Value::ConstMemberIterator Value::FindMember(const std::string_view _name) const noexcept
{
    const auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    if( o == nullptr )
        return g_EmptyObject.end();
    return std::ranges::find_if(**o, [_name](const Member &_m) { return _m.name.StringView() == _name; });
}

Value::MemberIterator Value::FindMember(const Value &_name) noexcept
{
    assert(_name.IsString());
    return FindMember(_name.StringView());
}

Value::ConstMemberIterator Value::FindMember(const Value &_name) const noexcept
{
    if( !_name.IsString() )
        return MemberEnd();
    return FindMember(_name.StringView());
}

Value::MemberIterator Value::MemberBegin() noexcept
{
    auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    assert(o != nullptr);
    return (*o)->begin();
}

Value::MemberIterator Value::MemberEnd() noexcept
{
    auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    assert(o != nullptr);
    return (*o)->end();
}

Value::ConstMemberIterator Value::MemberBegin() const noexcept
{
    const auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    return o ? (*o)->begin() : g_EmptyObject.begin();
}

Value::ConstMemberIterator Value::MemberEnd() const noexcept
{
    const auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    return o ? (*o)->end() : g_EmptyObject.end();
}

Value &Value::AddMember(const std::string_view _name, Value _value)
{
    auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    assert(o != nullptr);
    (*o)->emplace_back(Member{.name = Value{_name}, .value = std::move(_value)});
    return *this;
}

Value &Value::AddMember(Value _name, Value _value)
{
    assert(_name.IsString());
    auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    assert(o != nullptr);
    (*o)->emplace_back(Member{.name = std::move(_name), .value = std::move(_value)});
    return *this;
}

bool Value::RemoveMember(const std::string_view _name)
{
    auto *const o = std::get_if<std::unique_ptr<Object>>(&m_Data);
    if( o == nullptr )
        return false;
    const auto it = std::ranges::find_if(**o, [_name](const Member &_m) { return _m.name.StringView() == _name; });
    if( it == (*o)->end() )
        return false;
    (*o)->erase(it);
    return true;
}

bool Value::RemoveMember(const Value &_name)
{
    return _name.IsString() && RemoveMember(_name.StringView());
}

Value &Value::operator[](const std::string_view _name)
{
    const auto it = FindMember(_name);
    assert(it != MemberEnd());
    return it->value;
}

const Value &Value::operator[](const std::string_view _name) const
{
    const auto it = FindMember(_name);
    return it != MemberEnd() ? it->value : g_NullValue;
}

Value &Value::operator[](const Value &_name)
{
    assert(_name.IsString());
    return (*this)[_name.StringView()];
}

const Value &Value::operator[](const Value &_name) const
{
    assert(_name.IsString());
    return (*this)[_name.StringView()];
}

bool operator==(const Value &_lhs, const Value &_rhs) noexcept
{
    const Type lhs_type = _lhs.GetType();
    const Type rhs_type = _rhs.GetType();
    if( lhs_type != rhs_type )
        return false;

    switch( lhs_type ) {
        case Type::Null:
        case Type::False:
        case Type::True:
            return true;
        case Type::Number:
            return NumericEquals(_lhs, _rhs);
        case Type::String:
            return _lhs.StringView() == _rhs.StringView();
        case Type::Array: {
            const auto &a = *std::get<std::unique_ptr<Value::Array>>(_lhs.m_Data);
            const auto &b = *std::get<std::unique_ptr<Value::Array>>(_rhs.m_Data);
            return a == b;
        }
        case Type::Object: {
            const auto &a = *std::get<std::unique_ptr<Value::Object>>(_lhs.m_Data);
            const auto &b = *std::get<std::unique_ptr<Value::Object>>(_rhs.m_Data);
            if( a.size() != b.size() )
                return false;
            if( a.size() <= 16 ) {
                for( const auto &member : a ) {
                    const auto it = _rhs.FindMember(member.name.StringView());
                    if( it == _rhs.MemberEnd() || it->value != member.value )
                        return false;
                }
                return true;
            }
            try {
                ankerl::unordered_dense::map<std::string_view, const Value *> rhs_index;
                rhs_index.reserve(b.size());
                for( const auto &member : b )
                    rhs_index.emplace(member.name.StringView(), &member.value);
                for( const auto &member : a ) {
                    const auto it = rhs_index.find(member.name.StringView());
                    if( it == rhs_index.end() || *it->second != member.value )
                        return false;
                }
                return true;
            } catch( ... ) {
                for( const auto &member : a ) {
                    const auto it = _rhs.FindMember(member.name.StringView());
                    if( it == _rhs.MemberEnd() || it->value != member.value )
                        return false;
                }
                return true;
            }
        }
    }
    return false;
}

ParseResult ParseJSON(const std::string_view _json, const bool _allow_comments)
{
    ParseResult result;
    const yyjson_read_flag flags =
        _allow_comments ? (YYJSON_READ_ALLOW_COMMENTS | YYJSON_READ_ALLOW_TRAILING_COMMAS) : YYJSON_READ_NOFLAG;
    yyjson_read_err err{};
    // yyjson_read_opts does not mutate the buffer when YYJSON_READ_INSITU is not set.
    yyjson_doc *const doc = yyjson_read_opts(const_cast<char *>(_json.data()), _json.size(), flags, nullptr, &err);
    if( doc == nullptr ) {
        result.error = err.msg ? err.msg : "JSON parse error";
        result.error_offset = err.pos;
        return result;
    }

    result.value = FromYYJson(yyjson_doc_get_root(doc));
    yyjson_doc_free(doc);
    return result;
}

std::string SerializeJSON(const Value &_value, const bool _pretty)
{
    yyjson_mut_doc *const doc = yyjson_mut_doc_new(nullptr);
    if( doc == nullptr )
        return {};
    yyjson_mut_doc_set_root(doc, ToYYJson(doc, _value));

    const yyjson_write_flag flags = _pretty ? YYJSON_WRITE_PRETTY : YYJSON_WRITE_NOFLAG;
    size_t len = 0;
    char *const buf = yyjson_mut_write_opts(doc, flags, nullptr, &len, nullptr);
    yyjson_mut_doc_free(doc);
    if( buf == nullptr )
        return {};

    std::string out{buf, len};
    std::free(buf);
    return out;
}

Value MakeStandaloneString(const std::string_view _str)
{
    return Value{_str};
}

std::optional<bool> GetOptionalBoolFromObject(const Value &_value, const char *_name)
{
    if( !_value.IsObject() || _name == nullptr )
        return std::nullopt;
    const auto it = _value.FindMember(_name);
    if( it == _value.MemberEnd() || !it->value.IsBool() )
        return std::nullopt;
    return it->value.GetBool();
}

std::optional<int> GetOptionalIntFromObject(const Value &_value, const char *_name)
{
    if( !_value.IsObject() || _name == nullptr )
        return std::nullopt;
    const auto it = _value.FindMember(_name);
    if( it == _value.MemberEnd() || !it->value.IsInt() )
        return std::nullopt;
    return it->value.GetInt();
}

std::optional<const char *> GetOptionalStringFromObject(const Value &_value, const char *_name)
{
    if( !_value.IsObject() || _name == nullptr )
        return std::nullopt;
    const auto it = _value.FindMember(_name);
    if( it == _value.MemberEnd() || !it->value.IsString() )
        return std::nullopt;
    return it->value.GetString();
}

} // namespace nc::config
