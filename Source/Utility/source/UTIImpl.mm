// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Utility/UTIImpl.h>
#include <Base/algo.h>
#include <Foundation/Foundation.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <string>

namespace nc::utility {

namespace {
namespace uti_impl_detail {

constexpr size_t kMaxUTICacheSize = 16384;
constexpr size_t kStackExtBufSize = 64;

void LowercaseAsciiInto(std::string_view _src, char *_dst) noexcept
{
    for( size_t i = 0, n = _src.size(); i != n; ++i ) {
        const char c = _src[i];
        _dst[i] = (c >= 'A' && c <= 'Z') ? static_cast<char>(c + ('a' - 'A')) : c;
    }
}

NSString *StringFromView(std::string_view _view)
{
    return [[NSString alloc] initWithBytes:_view.data() length:_view.size() encoding:NSUTF8StringEncoding];
}

std::string StringFromNSString(NSString *_string)
{
    return _string.length != 0 ? std::string(_string.UTF8String) : std::string{};
}

} // namespace uti_impl_detail
} // namespace

std::string UTIDBImpl::UTIForExtension(std::string_view _extension) const
{
    if( _extension.empty() )
        return {};

    char stack_buf[uti_impl_detail::kStackExtBufSize];
    std::string heap_buf;
    std::string_view key;
    if( _extension.size() <= sizeof(stack_buf) ) {
        uti_impl_detail::LowercaseAsciiInto(_extension, stack_buf);
        key = {stack_buf, _extension.size()};
    }
    else {
        heap_buf.resize(_extension.size());
        uti_impl_detail::LowercaseAsciiInto(_extension, heap_buf.data());
        key = heap_buf;
    }

    {
        const std::shared_lock lock{m_ExtensionToUTILock};
        if( const auto i = m_ExtensionToUTI.find(key); i != std::end(m_ExtensionToUTI) )
            return i->second;
    }

    std::shared_ptr<InFlightEntry<std::string>> wait_entry;
    std::shared_ptr<InFlightEntry<std::string>> own_entry;
    {
        const std::lock_guard in_flight_lock{m_ExtensionInFlightLock};
        {
            const std::shared_lock cache_lock{m_ExtensionToUTILock};
            if( const auto i = m_ExtensionToUTI.find(key); i != std::end(m_ExtensionToUTI) )
                return i->second;
        }
        if( const auto it = m_ExtensionInFlight.find(key); it != m_ExtensionInFlight.end() ) {
            wait_entry = it->second;
        }
        else {
            own_entry = std::make_shared<InFlightEntry<std::string>>();
            m_ExtensionInFlight.emplace(std::string{key}, own_entry);
        }
    }

    if( wait_entry ) {
        std::unique_lock wait_lock{wait_entry->mutex};
        wait_entry->cv.wait(wait_lock, [&] { return wait_entry->done; });
        return wait_entry->value;
    }

    bool completed = false;
    const auto cleanup_on_failure = at_scope_end([&]() noexcept {
        if( completed )
            return;
        {
            const std::lock_guard in_flight_lock{m_ExtensionInFlightLock};
            if( const auto it = m_ExtensionInFlight.find(key);
                it != m_ExtensionInFlight.end() && it->second == own_entry ) {
                m_ExtensionInFlight.erase(it);
            }
        }
        {
            const std::lock_guard entry_lock{own_entry->mutex};
            own_entry->done = true;
        }
        own_entry->cv.notify_all();
    });

    std::string uti;
    @autoreleasepool {
        NSString *const extension = uti_impl_detail::StringFromView(key);
        // typeWithFilenameExtension: is constrained to public.data descendants; the old
        // LaunchServices query also recognized package types such as .app, .rtfd and .framework.
        UTType *const type = extension.length != 0 ? [UTType typeWithTag:extension
                                                                 tagClass:UTTagClassFilenameExtension
                                                         conformingToType:nil]
                                                   : nil;
        if( type != nil )
            uti = uti_impl_detail::StringFromNSString(type.identifier);
    }

    std::string cache_key{key};
    std::string cache_val{uti};
    std::string entry_val{uti};
    {
        const std::lock_guard in_flight_lock{m_ExtensionInFlightLock};
        {
            const std::unique_lock cache_lock{m_ExtensionToUTILock};
            if( m_ExtensionToUTI.size() >= uti_impl_detail::kMaxUTICacheSize )
                m_ExtensionToUTI.clear();
            m_ExtensionToUTI.emplace(std::move(cache_key), std::move(cache_val));
        }
        if( const auto it = m_ExtensionInFlight.find(key);
            it != m_ExtensionInFlight.end() && it->second == own_entry ) {
            m_ExtensionInFlight.erase(it);
        }
    }
    {
        const std::lock_guard entry_lock{own_entry->mutex};
        own_entry->value = std::move(entry_val);
        own_entry->done = true;
    }
    completed = true;
    own_entry->cv.notify_all();
    return uti;
}

bool UTIDBImpl::IsDeclaredUTI(std::string_view _uti) const
{
    if( IsDynamicUTI(_uti) )
        return false; // dynamic UTIs are never declared

    {
        const std::shared_lock lock{m_DeclaredLock};
        if( const auto it = m_DeclaredUTIs.find(_uti); it != m_DeclaredUTIs.end() )
            return it->second;
    }

    std::shared_ptr<InFlightEntry<bool>> wait_entry;
    std::shared_ptr<InFlightEntry<bool>> own_entry;
    {
        const std::lock_guard in_flight_lock{m_DeclaredInFlightLock};
        {
            const std::shared_lock cache_lock{m_DeclaredLock};
            if( const auto it = m_DeclaredUTIs.find(_uti); it != m_DeclaredUTIs.end() )
                return it->second;
        }
        if( const auto it = m_DeclaredInFlight.find(_uti); it != m_DeclaredInFlight.end() ) {
            wait_entry = it->second;
        }
        else {
            own_entry = std::make_shared<InFlightEntry<bool>>();
            m_DeclaredInFlight.emplace(std::string{_uti}, own_entry);
        }
    }

    if( wait_entry ) {
        std::unique_lock wait_lock{wait_entry->mutex};
        wait_entry->cv.wait(wait_lock, [&] { return wait_entry->done; });
        return wait_entry->value;
    }

    bool completed = false;
    const auto cleanup_on_failure = at_scope_end([&]() noexcept {
        if( completed )
            return;
        {
            const std::lock_guard in_flight_lock{m_DeclaredInFlightLock};
            if( const auto it = m_DeclaredInFlight.find(_uti);
                it != m_DeclaredInFlight.end() && it->second == own_entry ) {
                m_DeclaredInFlight.erase(it);
            }
        }
        {
            const std::lock_guard entry_lock{own_entry->mutex};
            own_entry->done = true;
        }
        own_entry->cv.notify_all();
    });

    bool declared = false;
    @autoreleasepool {
        NSString *const identifier = uti_impl_detail::StringFromView(_uti);
        UTType *const type = identifier.length != 0 ? [UTType typeWithIdentifier:identifier] : nil;
        declared = type != nil && type.isDeclared;
    }

    std::string cache_key{_uti};
    {
        const std::lock_guard in_flight_lock{m_DeclaredInFlightLock};
        {
            const std::unique_lock cache_lock{m_DeclaredLock};
            if( m_DeclaredUTIs.size() >= uti_impl_detail::kMaxUTICacheSize )
                m_DeclaredUTIs.clear();
            m_DeclaredUTIs.emplace(std::move(cache_key), declared);
        }
        if( const auto it = m_DeclaredInFlight.find(_uti); it != m_DeclaredInFlight.end() && it->second == own_entry ) {
            m_DeclaredInFlight.erase(it);
        }
    }
    {
        const std::lock_guard entry_lock{own_entry->mutex};
        own_entry->value = declared;
        own_entry->done = true;
    }
    completed = true;
    own_entry->cv.notify_all();
    return declared;
}

bool UTIDBImpl::IsDynamicUTI(std::string_view _uti) const
{
    constexpr std::string_view prefix = "dyn.a";
    return _uti.starts_with(prefix);
}

bool UTIDBImpl::ConformsTo(std::string_view _uti, std::string_view _conforms_to) const
{
    {
        const std::shared_lock lock{m_ConformsToLock};
        if( const auto it = m_ConformsTo.find(_uti); it != m_ConformsTo.end() )
            return it->second != nullptr && it->second->contains(_conforms_to);
    }

    std::shared_ptr<InFlightEntry<std::shared_ptr<const UTISet>>> wait_entry;
    std::shared_ptr<InFlightEntry<std::shared_ptr<const UTISet>>> own_entry;
    {
        const std::lock_guard in_flight_lock{m_ConformsToInFlightLock};
        {
            const std::shared_lock cache_lock{m_ConformsToLock};
            if( const auto it = m_ConformsTo.find(_uti); it != m_ConformsTo.end() )
                return it->second != nullptr && it->second->contains(_conforms_to);
        }
        if( const auto it = m_ConformsToInFlight.find(_uti); it != m_ConformsToInFlight.end() ) {
            wait_entry = it->second;
        }
        else {
            own_entry = std::make_shared<InFlightEntry<std::shared_ptr<const UTISet>>>();
            m_ConformsToInFlight.emplace(std::string{_uti}, own_entry);
        }
    }

    if( wait_entry ) {
        std::unique_lock wait_lock{wait_entry->mutex};
        wait_entry->cv.wait(wait_lock, [&] { return wait_entry->done; });
        return wait_entry->value != nullptr && wait_entry->value->contains(_conforms_to);
    }

    bool completed = false;
    const auto cleanup_on_failure = at_scope_end([&]() noexcept {
        if( completed )
            return;
        {
            const std::lock_guard in_flight_lock{m_ConformsToInFlightLock};
            if( const auto it = m_ConformsToInFlight.find(_uti);
                it != m_ConformsToInFlight.end() && it->second == own_entry ) {
                m_ConformsToInFlight.erase(it);
            }
        }
        {
            const std::lock_guard entry_lock{own_entry->mutex};
            own_entry->done = true;
        }
        own_entry->cv.notify_all();
    });

    auto built_set = std::make_shared<UTISet>();
    @autoreleasepool {
        NSString *const identifier = uti_impl_detail::StringFromView(_uti);
        UTType *const type = identifier.length != 0 ? [UTType typeWithIdentifier:identifier] : nil;
        for( UTType *const supertype in type.supertypes )
            built_set->emplace(uti_impl_detail::StringFromNSString(supertype.identifier));
    }
    std::shared_ptr<const UTISet> conforming_utis = std::move(built_set);

    std::string cache_key{_uti};
    {
        const std::lock_guard in_flight_lock{m_ConformsToInFlightLock};
        {
            const std::unique_lock cache_lock{m_ConformsToLock};
            if( m_ConformsTo.size() >= uti_impl_detail::kMaxUTICacheSize )
                m_ConformsTo.clear();
            m_ConformsTo.emplace(std::move(cache_key), conforming_utis);
        }
        if( const auto it = m_ConformsToInFlight.find(_uti);
            it != m_ConformsToInFlight.end() && it->second == own_entry ) {
            m_ConformsToInFlight.erase(it);
        }
    }
    {
        const std::lock_guard entry_lock{own_entry->mutex};
        own_entry->value = conforming_utis;
        own_entry->done = true;
    }
    completed = true;
    own_entry->cv.notify_all();
    return conforming_utis->contains(_conforms_to);
}

} // namespace nc::utility
