// Copyright (C) 2017-2022 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelDataSelection.h"
#include <Utility/ExtensionLowercaseComparison.h>
#include "PanelData.h"
#include "PanelDataItemVolatileData.h"
#include <VFS/VFS.h>
#include <pstld/pstld.h>

namespace nc::panel::data {

static constexpr size_t g_ParallelSelectionMaskThreshold = 10'000;

SelectionBuilder::SelectionBuilder(const Model &_pd, bool _ignore_dirs_on_mask)
    : m_Data(_pd), m_IgnoreDirectoriesOnMaskSelection(_ignore_dirs_on_mask)
{
}

std::vector<bool> SelectionBuilder::SelectionByExtension(const std::string &_extension, bool _result_selection) const
{
    auto &comparison = utility::ExtensionLowercaseComparison::Instance();
    const auto extension = comparison.ExtensionToLowercase(_extension);
    const auto empty = extension.empty();
    const auto &sorted = m_Data.SortedDirectoryEntries();
    const size_t count = sorted.size();

    std::vector<bool> selection(count);
    const auto &listing = m_Data.Listing();
    for( size_t i = 0; i != count; ++i ) {
        const unsigned raw_index = sorted[i];
        selection[i] = m_Data.VolatileDataAtRawPosition(static_cast<int>(raw_index)).is_selected();

        if( m_IgnoreDirectoriesOnMaskSelection && listing.IsDir(raw_index) )
            continue;

        bool legit = false;
        if( listing.HasExtension(raw_index) ) {
            if( comparison.Equal(listing.Extension(raw_index), extension) )
                legit = true;
        }
        else if( empty )
            legit = true;

        if( legit )
            selection[i] = _result_selection;
    }
    return selection;
}

std::vector<bool> SelectionBuilder::SelectionByMask(const utility::FileMask &_mask, bool _result_selection) const
{
    const auto &sorted = m_Data.SortedDirectoryEntries();
    const size_t count = sorted.size();
    std::vector<bool> selection(count);
    const auto &listing = m_Data.Listing();

    if( count >= g_ParallelSelectionMaskThreshold ) {
        std::vector<uint8_t> flags(count);
        pstld::transform(sorted.begin(), sorted.end(), flags.begin(), [&](const unsigned _raw_index) -> uint8_t {
            bool sel = m_Data.VolatileDataAtRawPosition(static_cast<int>(_raw_index)).is_selected();
            if( m_IgnoreDirectoriesOnMaskSelection && listing.IsDir(_raw_index) )
                return sel ? 1U : 0U;
            if( _mask.MatchName(listing.DisplayFilename(_raw_index)) )
                sel = _result_selection;
            return sel ? 1U : 0U;
        });
        for( size_t i = 0; i != count; ++i )
            selection[i] = (flags[i] != 0U);
        return selection;
    }

    for( size_t i = 0; i != count; ++i ) {
        const unsigned raw_index = sorted[i];
        selection[i] = m_Data.VolatileDataAtRawPosition(static_cast<int>(raw_index)).is_selected();

        if( m_IgnoreDirectoriesOnMaskSelection && listing.IsDir(raw_index) )
            continue;

        if( _mask.MatchName(listing.DisplayFilename(raw_index)) )
            selection[i] = _result_selection;
    }

    return selection;
}

std::vector<bool> SelectionBuilder::InvertSelection() const
{
    const auto count = m_Data.SortedEntriesCount();
    std::vector<bool> selection(count);
    for( int i = 0; i < count; ++i )
        selection[i] = !m_Data.VolatileDataAtSortPosition(i).is_selected();
    return selection;
}

} // namespace nc::panel::data
