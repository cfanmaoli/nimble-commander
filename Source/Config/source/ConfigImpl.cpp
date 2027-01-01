// Copyright (C) 2015-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ConfigImpl.h"
#include "Log.h"
#include <Base/algo.h>
#include <algorithm>
#include <stdexcept>

namespace nc::config {

static Value ParseDefaultsOrThrow(std::string_view _default_document);
static Value ParseOverwritesOrReturnNull(std::string_view _overwrites_document);

static const Value *FindNode(std::string_view _path, const Value &_root) noexcept;
static std::pair<const Value *, std::string_view> FindParentNode(std::string_view _path, const Value &_root) noexcept;
static Value MergeDocuments(const Value &_main, const Value &_overwrites);
Value BuildOverwrites(const Value &_defaults, const Value &_staging);
static std::vector<std::string> ListDifferences(const Value &_original_document, const Value &_new_document);
static std::string Serialize(const Value &_document);

ConfigImpl::ConfigImpl(std::string_view _default_document,
                       std::shared_ptr<OverwritesStorage> _storage,
                       std::shared_ptr<Executor> _overwrites_dump_executor,
                       std::shared_ptr<Executor> _overwrites_reload_executor)
    : m_OverwritesStorage(_storage), m_OverwritesDumpExecutor(_overwrites_dump_executor),
      m_OverwritesReloadExecutor(_overwrites_reload_executor)
{
    if( _storage == nullptr )
        throw std::invalid_argument("ConfigImpl::ConfigImpl: overwrites storage can't be nullptr");

    if( _overwrites_dump_executor == nullptr || _overwrites_reload_executor == nullptr )
        throw std::invalid_argument("ConfigImpl::ConfigImpl: executor can't be nullptr");

    m_Defaults = ParseDefaultsOrThrow(_default_document);

    bool merged = false;
    if( auto overwrites_text = m_OverwritesStorage->Read() ) {
        const auto overwrites_document = ParseOverwritesOrReturnNull(*overwrites_text);
        if( !overwrites_document.IsNull() ) {
            m_Document = MergeDocuments(m_Defaults, overwrites_document);
            merged = true;
        }
    }
    if( !merged )
        m_Document = m_Defaults;

    m_OverwritesStorage->SetExternalChangeCallback([this, gate = m_LifetimeGate] {
        if( !gate->TryEnter() )
            return;
        const auto leave = at_scope_end([gate] { gate->Leave(); });
        OverwritesDidChange();
    });
}

ConfigImpl::~ConfigImpl()
{
    m_OverwritesStorage->SetExternalChangeCallback(nullptr);
    std::unique_lock lock{m_LifetimeGate->mutex};
    m_LifetimeGate->alive = false;
    m_LifetimeGate->cv.wait(lock, [&] { return m_LifetimeGate->active == 0; });
}

bool ConfigImpl::Has(std::string_view _path) const
{
    const std::shared_lock lock{m_DocumentLock};
    return FindInDocument_Unlocked(_path) != nullptr;
}

const Value *ConfigImpl::FindInDocument_Unlocked(std::string_view _path) const noexcept
{
    return FindNode(_path, m_Document);
}

const Value *ConfigImpl::FindInDefaults_Unlocked(std::string_view _path) const noexcept
{
    return FindNode(_path, m_Defaults);
}

Value ConfigImpl::Get(std::string_view _path) const
{
    {
        const std::shared_lock lock{m_DocumentLock};
        if( const auto *const value = FindInDocument_Unlocked(_path) )
            return *value;
    }
    Log::Error("Couldn't find config path: {}", _path);
    return Value{kNullType};
}

Value ConfigImpl::GetDefault(std::string_view _path) const
{
    if( const auto *const value = FindInDefaults_Unlocked(_path) )
        return *value;
    Log::Error("Couldn't find config path: {}", _path);
    return Value{kNullType};
}

std::string ConfigImpl::GetString(std::string_view _path) const noexcept
{
    {
        const std::shared_lock lock{m_DocumentLock};
        if( const auto *const value = FindInDocument_Unlocked(_path) ) {
            if( value->GetType() == Type::String ) {
                return std::string{value->GetString(), value->GetStringLength()};
            }
            else {
                Log::Error("Config path doesn't contain a string: {}", _path);
            }
        }
        else {
            Log::Error("Couldn't find config path: {}", _path);
        }
    }
    return {};
}

bool ConfigImpl::GetBool(std::string_view _path) const noexcept
{
    {
        const std::shared_lock lock{m_DocumentLock};
        if( const auto *const value = FindInDocument_Unlocked(_path) )
            return value->GetType() == Type::True;
    }
    Log::Error("Couldn't find config path: {}", _path);
    return false;
}

template <typename T>
inline T ExtractNumericAs(const Value &_value) noexcept
{
    if( _value.IsInt() )
        return static_cast<T>(_value.GetInt());
    else if( _value.IsUint() )
        return static_cast<T>(_value.GetUint());
    else if( _value.IsInt64() )
        return static_cast<T>(_value.GetInt64());
    else if( _value.IsUint64() )
        return static_cast<T>(_value.GetUint64());
    else if( _value.IsDouble() )
        return static_cast<T>(_value.GetDouble());
    else
        return T{};
}

int ConfigImpl::GetInt(std::string_view _path) const noexcept
{
    const std::shared_lock lock{m_DocumentLock};
    if( const auto *const value = FindInDocument_Unlocked(_path) ) {
        if( value->GetType() == Type::Number ) {
            return ExtractNumericAs<int>(*value);
        }
        else {
            Log::Error("Config path doesn't contain a number: {}", _path);
        }
    }
    else {
        Log::Error("Couldn't find config path: {}", _path);
    }
    return 0;
}

unsigned int ConfigImpl::GetUInt(std::string_view _path) const noexcept
{
    const std::shared_lock lock{m_DocumentLock};
    if( const auto *const value = FindInDocument_Unlocked(_path) ) {
        if( value->GetType() == Type::Number ) {
            return ExtractNumericAs<unsigned int>(*value);
        }
        else {
            Log::Error("Config path doesn't contain a number: {}", _path);
        }
    }
    else {
        Log::Error("Couldn't find config path: {}", _path);
    }
    return 0;
}

long ConfigImpl::GetLong(std::string_view _path) const noexcept
{
    const std::shared_lock lock{m_DocumentLock};
    if( const auto *const value = FindInDocument_Unlocked(_path) ) {
        if( value->GetType() == Type::Number ) {
            return ExtractNumericAs<long>(*value);
        }
        else {
            Log::Error("Config path doesn't contain a number: {}", _path);
        }
    }
    else {
        Log::Error("Couldn't find config path: {}", _path);
    }
    return 0;
}

unsigned long ConfigImpl::GetULong(std::string_view _path) const noexcept
{
    const std::shared_lock lock{m_DocumentLock};
    if( const auto *const value = FindInDocument_Unlocked(_path) ) {
        if( value->GetType() == Type::Number ) {
            return ExtractNumericAs<unsigned long>(*value);
        }
        else {
            Log::Error("Config path doesn't contain a number: {}", _path);
        }
    }
    else {
        Log::Error("Couldn't find config path: {}", _path);
    }
    return 0;
}

double ConfigImpl::GetDouble(std::string_view _path) const noexcept
{
    const std::shared_lock lock{m_DocumentLock};
    if( const auto *const value = FindInDocument_Unlocked(_path) ) {
        if( value->GetType() == Type::Number ) {
            return ExtractNumericAs<double>(*value);
        }
        else {
            Log::Error("Config path doesn't contain a number: {}", _path);
        }
    }
    else {
        Log::Error("Couldn't find config path: {}", _path);
    }
    return 0.;
}

void ConfigImpl::Set(std::string_view _path, const Value &_value)
{
    SetInternal(_path, _value);
}

void ConfigImpl::Set(std::string_view _path, int _value)
{
    SetInternal(_path, Value(_value));
}

void ConfigImpl::Set(std::string_view _path, unsigned int _value)
{
    SetInternal(_path, Value(_value));
}

void ConfigImpl::Set(std::string_view _path, long _value)
{
    SetInternal(_path, Value(_value));
}

void ConfigImpl::Set(std::string_view _path, unsigned long _value)
{
    SetInternal(_path, Value(_value));
}

void ConfigImpl::Set(std::string_view _path, double _value)
{
    SetInternal(_path, Value(_value));
}

void ConfigImpl::Set(std::string_view _path, bool _value)
{
    SetInternal(_path, Value(_value));
}

void ConfigImpl::Set(std::string_view _path, const char *_value)
{
    if( _value == nullptr )
        return;
    Set(_path, std::string_view{_value});
}

void ConfigImpl::Set(std::string_view _path, std::string_view _value)
{
    SetInternal(_path, Value{_value});
}

void ConfigImpl::SetInternal(std::string_view _path, const Value &_value)
{
    if( _path.empty() )
        return;

    if( ReplaceOrInsert(_path, _value) ) {
        FireObservers(_path);
        MarkDirty();
    }
}

bool ConfigImpl::ReplaceOrInsert(std::string_view _path, const Value &_value)
{
    const std::unique_lock lock{m_DocumentLock};

    const auto [const_node, path_left] = FindParentNode(_path, m_Document);
    if( const_node == nullptr || path_left.empty() )
        return false;

    auto *const node = const_cast<Value *>(const_node);
    if( const auto member_it = node->FindMember(path_left); member_it != node->MemberEnd() ) {
        if( member_it->value == _value )
            return false;

        member_it->value = _value;
    }
    else {
        node->AddMember(path_left, _value);
    }
    return true;
}

Token ConfigImpl::Observe(std::string_view _path, std::function<void()> _on_change)
{
    if( !_on_change || _path.empty() )
        return CreateToken(0);

    const auto token = m_ObservationToken++;
    auto observer = base::intrusive_ptr{new Observer{token, std::move(_on_change)}};

    InsertObserver(_path, std::move(observer));

    return CreateToken(token);
}

void ConfigImpl::ObserveForever(std::string_view _path, std::function<void()> _on_change)
{
    if( !_on_change || _path.empty() )
        return;

    auto observer = base::intrusive_ptr{new Observer{0, std::move(_on_change)}};
    InsertObserver(_path, std::move(observer));
}

void ConfigImpl::InsertObserver(std::string_view _path, base::intrusive_ptr<const Observer> _observer)
{
    const auto token = _observer->token;
    const auto lock = std::lock_guard{m_ObserversLock};
    if( const auto current_observers_it = m_Observers.find(_path); current_observers_it != std::end(m_Observers) ) {
        // somebody is already watching this path
        const auto &existing = current_observers_it->second->observers;
        const auto new_observers = base::intrusive_ptr{new Observers};
        new_observers->observers.reserve(existing.size() + 1);
        new_observers->observers.insert(new_observers->observers.end(), existing.begin(), existing.end());
        new_observers->observers.emplace_back(std::move(_observer));
        current_observers_it->second = new_observers;
        if( token != 0 )
            m_TokenToPath.emplace(token, current_observers_it->first);
    }
    else {
        // it's the first request to observe this path
        auto new_observers = base::intrusive_ptr{new Observers};
        new_observers->observers.emplace_back(std::move(_observer));
        const auto [it, _] = m_Observers.emplace(std::string{_path}, std::move(new_observers));
        if( token != 0 )
            m_TokenToPath.emplace(token, it->first);
    }
}

void ConfigImpl::DropToken(unsigned long _number)
{
    if( _number == 0 )
        return;

    ObserverPtr observer;
    {
        const auto lock = std::lock_guard{m_ObserversLock};
        if( const auto token_it = m_TokenToPath.find(_number); token_it != m_TokenToPath.end() ) {
            const auto observers_it = m_Observers.find(token_it->second);
            m_TokenToPath.erase(token_it);
            if( observers_it != m_Observers.end() ) {
                auto &observers = observers_it->second->observers;
                const auto to_drop_it =
                    std::ranges::find_if(observers, [_number](const auto &obs) { return obs->token == _number; });
                if( to_drop_it != end(observers) ) {
                    observer = *to_drop_it; // hold strong ref across lock release

                    if( observers.size() > 1 ) {
                        auto new_observers = base::intrusive_ptr{new Observers};
                        new_observers->observers.reserve(observers.size() - 1);
                        std::copy(observers.begin(), to_drop_it, std::back_inserter(new_observers->observers));
                        std::copy(std::next(to_drop_it), observers.end(), std::back_inserter(new_observers->observers));
                        observers_it->second = std::move(new_observers);
                    }
                    else {
                        m_Observers.erase(observers_it);
                    }
                }
            }
        }
    }

    if( observer ) {
        // Release m_ObserversLock before acquiring observer->lock to prevent AB-BA deadlocks with
        // callbacks that register or drop other observers while keeping post-DropToken silence
        // and re-entrant self-removal intact.
        const auto observer_guard = std::lock_guard{observer->lock};
        observer->was_removed = true;
    }
}

void ConfigImpl::FireObservers(std::string_view _path) const
{
    if( const auto observers = FindObservers(_path) ) {
        for( const auto &observer : observers->observers ) {
            const auto lock = std::lock_guard{observer->lock};
            if( !observer->was_removed ) {
                observer->callback();
            }
        }
    }
}

base::intrusive_ptr<const ConfigImpl::Observers> ConfigImpl::FindObservers(std::string_view _path) const
{
    const auto lock = std::lock_guard{m_ObserversLock};
    if( const auto observers_it = m_Observers.find(_path); observers_it != std::end(m_Observers) )
        return observers_it->second;
    return nullptr;
}

void ConfigImpl::MarkDirty()
{
    m_Dirty.store(true, std::memory_order_seq_cst);
    bool expected = false;
    if( m_WriteScheduled.compare_exchange_strong(expected, true, std::memory_order_seq_cst) ) {
        m_OverwritesDumpExecutor->Execute([this, gate = m_LifetimeGate] {
            if( !gate->TryEnter() )
                return;
            const auto leave = at_scope_end([gate] { gate->Leave(); });
            WriteOverwrites();
        });
    }
}

void ConfigImpl::WriteOverwrites()
{
    const auto write_lock = std::lock_guard{m_WriteMutex};
    for( ;; ) {
        if( !m_Dirty.exchange(false, std::memory_order_seq_cst) ) {
            m_WriteScheduled.store(false, std::memory_order_seq_cst);
            if( !m_Dirty.load(std::memory_order_seq_cst) )
                break;
            continue;
        }

        Value doc_snapshot;
        {
            const std::shared_lock lock{m_DocumentLock};
            doc_snapshot = m_Document;
        }

        const Value overwrites_document = BuildOverwrites(m_Defaults, doc_snapshot);
        const auto overwrites_json = Serialize(overwrites_document);
        m_OverwritesStorage->Write(overwrites_json);
    }
}

void ConfigImpl::ResetToDefaults()
{
    std::vector<std::string> diffs;
    {
        const std::unique_lock lock{m_DocumentLock};
        diffs = ListDifferences(m_Document, m_Defaults);
        m_Document = m_Defaults;
    }
    if( diffs.empty() )
        return;

    m_Dirty.store(true, std::memory_order_seq_cst);
    WriteOverwrites();

    FireObservers(begin(diffs), end(diffs));
}

void ConfigImpl::Commit()
{
    // Always acquire m_WriteMutex inside WriteOverwrites() so Commit() never returns early while
    // another thread is mid-write with both m_Dirty and m_WriteScheduled temporarily false.
    WriteOverwrites();
}

void ConfigImpl::OverwritesDidChange()
{
    if( !m_ReadScheduled.test_and_set() ) {
        m_OverwritesReloadExecutor->Execute([this, gate = m_LifetimeGate] {
            if( !gate->TryEnter() )
                return;
            const auto leave = at_scope_end([gate] { gate->Leave(); });
            ReloadOverwrites();
        });
    }
}

void ConfigImpl::ReloadOverwrites()
{
    const auto clear_read_flag = at_scope_end([this] { m_ReadScheduled.clear(); });

    auto new_overwrites_text = m_OverwritesStorage->Read();
    if( new_overwrites_text == std::nullopt )
        return;

    const auto new_overwrites_document = ParseOverwritesOrReturnNull(*new_overwrites_text);
    if( new_overwrites_document.IsNull() )
        return;

    const auto new_document = MergeDocuments(m_Defaults, new_overwrites_document);

    std::vector<std::string> diffs;
    {
        const std::unique_lock lock{m_DocumentLock};
        diffs = ListDifferences(m_Document, new_document);
        m_Document = new_document;
    }

    FireObservers(begin(diffs), end(diffs));
}

ConfigImpl::Observer::Observer(unsigned long _token, std::function<void()> _callback) noexcept
    : token{_token}, callback{std::move(_callback)}
{
}

static Value ParseDefaultsOrThrow(std::string_view _default_document)
{
    if( _default_document.empty() ) {
        return Value{kObjectType};
    }

    auto parsed = ParseJSON(_default_document, true);
    if( !parsed ) {
        throw std::invalid_argument{parsed.error};
    }

    return std::move(*parsed.value);
}

static Value ParseOverwritesOrReturnNull(std::string_view _overwrites_document)
{
    if( _overwrites_document.empty() )
        return Value{kNullType};

    auto parsed = ParseJSON(_overwrites_document, true);
    if( !parsed || !parsed.value->IsObject() )
        return Value{kNullType};

    return std::move(*parsed.value);
}

static const Value *FindNode(const std::string_view _path, const Value &_root) noexcept
{
    const auto *root = &_root;
    auto path = _path;
    size_t p;

    while( (p = path.find_first_of('.')) != std::string_view::npos ) {
        const auto part_name = path.substr(0, p);
        const auto member_it = root->FindMember(part_name);
        if( member_it == root->MemberEnd() )
            return nullptr;

        root = &member_it->value;
        if( root->GetType() != Type::Object )
            return nullptr;

        path = p + 1 < path.length() ? path.substr(p + 1) : std::string_view{};
    }

    const auto leaf_it = root->FindMember(path);
    if( leaf_it == root->MemberEnd() )
        return nullptr;

    return &leaf_it->value;
}

static std::pair<const Value *, std::string_view> FindParentNode(std::string_view _path, const Value &_root) noexcept
{
    const auto *root = &_root;
    auto path = _path;
    size_t p;

    while( (p = path.find_first_of('.')) != std::string_view::npos ) {
        const auto part_name = path.substr(0, p);
        const auto member_it = root->FindMember(part_name);
        if( member_it == root->MemberEnd() )
            return {nullptr, ""};

        root = &member_it->value;
        if( root->GetType() != Type::Object )
            return {nullptr, ""};

        path = p + 1 < path.length() ? path.substr(p + 1) : std::string_view{};
    }
    return {root, path};
}

static void TraverseRecursivelyAndMarkEachMember(const Value &_object,
                                                 const std::string &_path_prefix,
                                                 std::vector<std::string> &_changes_list)
{
    assert(_object.GetType() == Type::Object);

    for( auto i = _object.MemberBegin(), e = _object.MemberEnd(); i != e; ++i ) {
        _changes_list.emplace_back(_path_prefix + i->name.GetString());

        if( i->value.GetType() == Type::Object ) {
            const auto prefix = _path_prefix + i->name.GetString() + ".";
            TraverseRecursivelyAndMarkEachMember(i->value, prefix, _changes_list);
        }
    }
}

static void MergeObjectsRecursively(Value &_target, const Value &_main, const Value &_overwrites)
{
    assert(_target.GetType() == Type::Object);
    assert(_main.GetType() == Type::Object);
    assert(_overwrites.GetType() == Type::Object);

    _target.ReserveObject(_main.MemberCount() + _overwrites.MemberCount());

    for( auto main_it = _main.MemberBegin(), main_e = _main.MemberEnd(); main_it != main_e; ++main_it ) {
        const auto &member_name = main_it->name;

        const auto overwrite_it = _overwrites.FindMember(member_name);
        if( overwrite_it == _overwrites.MemberEnd() ) {
            // this entry is absent in the 'overwrites' document
            // => just copy the value from the 'main' document and be done with it.
            _target.AddMember(member_name, main_it->value);
        }
        else {
            // we have an overwrite for this member
            if( main_it->value.GetType() == overwrite_it->value.GetType() &&
                main_it->value.GetType() == Type::Object ) {
                // .. which is an object => add an empty object and go into it recursively.
                _target.AddMember(member_name, Value{kObjectType});
                auto &added_member = std::prev(_target.MemberEnd())->value;

                MergeObjectsRecursively(added_member, main_it->value, overwrite_it->value);
            }
            else {
                // .. copy the value from the overwrite.
                _target.AddMember(member_name, overwrite_it->value);
            }
        }
    }

    // now we iterate overwrites instead of the main document and everything which was
    // missed during the previous iteration, i.e. values which are absent in the original document.
    for( auto overwrites_it = _overwrites.MemberBegin(), overwrites_e = _overwrites.MemberEnd();
         overwrites_it != overwrites_e;
         ++overwrites_it ) {
        const auto &member_name = overwrites_it->name;

        if( _main.FindMember(member_name) != _main.MemberEnd() )
            continue;

        _target.AddMember(member_name, overwrites_it->value);
    }
}

static Value MergeDocuments(const Value &_main, const Value &_overwrites)
{
    assert(_main.GetType() == Type::Object);
    assert(_overwrites.GetType() == Type::Object);

    Value new_document{kObjectType};
    MergeObjectsRecursively(new_document, _main, _overwrites);
    return new_document;
}

// _staging = _defaults + _overwrites =>
// _overwrites = _staging - _defaults
static void BuildOverwritesRecursive(const Value &_defaults, const Value &_staging, Value &_overwrites)
{
    for( auto i = _staging.MemberBegin(), e = _staging.MemberEnd(); i != e; ++i ) {
        const auto &staging_name = i->name;
        const auto &staging_val = i->value;

        const auto defaults_it = _defaults.FindMember(staging_name);
        if( defaults_it == _defaults.MemberEnd() ) {
            // no such item in defaults -> should be placed in overwrites
            _overwrites.AddMember(staging_name, staging_val);
        }
        else {
            const auto &defaults_val = defaults_it->value;
            if( defaults_val.GetType() == Type::Object && staging_val.GetType() == Type::Object ) {
                // adding an empty object.
                _overwrites.AddMember(staging_name, Value{kObjectType});
                BuildOverwritesRecursive(defaults_val, staging_val, _overwrites[staging_name]);
            }
            else if( defaults_val != staging_val ) {
                _overwrites.AddMember(staging_name, staging_val);
            }
        }
    }
}

Value BuildOverwrites(const Value &_defaults, const Value &_staging)
{
    if( _defaults.GetType() != Type::Object || _staging.GetType() != Type::Object )
        return Value{kObjectType};

    Value overwrites{kObjectType};
    BuildOverwritesRecursive(_defaults, _staging, overwrites);
    return overwrites;
}

static void ListDifferencesRecursively(const Value &_original,
                                       const Value &_new,
                                       const std::string &_path_prefix,
                                       std::vector<std::string> &_changes)
{
    assert(_original.GetType() == Type::Object);
    assert(_new.GetType() == Type::Object);

    for( auto original_it = _original.MemberBegin(), original_e = _original.MemberEnd(); original_it != original_e;
         ++original_it ) {
        const auto &name = original_it->name;

        const auto new_it = _new.FindMember(name);
        if( new_it == _new.MemberEnd() ) {
            _changes.emplace_back(_path_prefix + name.GetString());

            if( original_it->value.GetType() == Type::Object )
                TraverseRecursivelyAndMarkEachMember(
                    original_it->value, _path_prefix + name.GetString() + ".", _changes);
        }
        else {
            if( original_it->value.GetType() == new_it->value.GetType() ) {
                const auto common_type = original_it->value.GetType();
                if( common_type == Type::Object ) {
                    ListDifferencesRecursively(
                        original_it->value, new_it->value, _path_prefix + name.GetString() + ".", _changes);
                }
                else {
                    if( original_it->value != new_it->value )
                        _changes.emplace_back(_path_prefix + name.GetString());
                }
            }
            else {
                _changes.emplace_back(_path_prefix + name.GetString());

                if( original_it->value.GetType() == Type::Object )
                    TraverseRecursivelyAndMarkEachMember(
                        original_it->value, _path_prefix + name.GetString() + ".", _changes);
                else if( new_it->value.GetType() == Type::Object )
                    TraverseRecursivelyAndMarkEachMember(
                        new_it->value, _path_prefix + name.GetString() + ".", _changes);
            }
        }
    }

    for( auto new_it = _new.MemberBegin(), new_e = _new.MemberEnd(); new_it != new_e; ++new_it ) {
        const auto &name = new_it->name;

        if( _original.FindMember(name) != _original.MemberEnd() )
            continue;

        _changes.emplace_back(_path_prefix + name.GetString());
        if( new_it->value.GetType() == Type::Object )
            TraverseRecursivelyAndMarkEachMember(new_it->value, _path_prefix + name.GetString() + ".", _changes);
    }
}

static std::vector<std::string> ListDifferences(const Value &_original_document, const Value &_new_document)
{
    if( _original_document.GetType() != Type::Object || _new_document.GetType() != Type::Object )
        return {};

    std::vector<std::string> diffs;
    ListDifferencesRecursively(_original_document, _new_document, "", diffs);
    return diffs;
}

static std::string Serialize(const Value &_document)
{
    return SerializeJSON(_document, true);
}

} // namespace nc::config
