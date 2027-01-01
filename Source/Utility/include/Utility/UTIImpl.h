// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "UTI.h"
#include <condition_variable>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <Base/UnorderedUtil.h>

namespace nc::utility {

class UTIDBImpl : public UTIDB
{
public:
    std::string UTIForExtension(std::string_view _extension) const override;

    bool IsDeclaredUTI(std::string_view _uti) const override;

    bool IsDynamicUTI(std::string_view _uti) const override;

    bool ConformsTo(std::string_view _uti, std::string_view _conforms_to) const override;

private:
    using UTISet = ankerl::unordered_dense::set<std::string, UnorderedStringHashEqual, UnorderedStringHashEqual>;

    template <class T>
    struct InFlightEntry {
        std::mutex mutex;
        std::condition_variable cv;
        bool done = false;
        T value{};
    };

    template <class T>
    using InFlightMap = ankerl::unordered_dense::
        map<std::string, std::shared_ptr<InFlightEntry<T>>, UnorderedStringHashEqual, UnorderedStringHashEqual>;

    mutable ankerl::unordered_dense::map<std::string, std::string, UnorderedStringHashEqual, UnorderedStringHashEqual>
        m_ExtensionToUTI;
    mutable std::shared_mutex m_ExtensionToUTILock;
    mutable InFlightMap<std::string> m_ExtensionInFlight;
    mutable std::mutex m_ExtensionInFlightLock;

    mutable ankerl::unordered_dense::
        map<std::string, std::shared_ptr<const UTISet>, UnorderedStringHashEqual, UnorderedStringHashEqual>
            m_ConformsTo;
    mutable std::shared_mutex m_ConformsToLock;
    mutable InFlightMap<std::shared_ptr<const UTISet>> m_ConformsToInFlight;
    mutable std::mutex m_ConformsToInFlightLock;

    mutable ankerl::unordered_dense::map<std::string, bool, UnorderedStringHashEqual, UnorderedStringHashEqual>
        m_DeclaredUTIs;
    mutable std::shared_mutex m_DeclaredLock;
    mutable InFlightMap<bool> m_DeclaredInFlight;
    mutable std::mutex m_DeclaredInFlightLock;
};

} // namespace nc::utility
