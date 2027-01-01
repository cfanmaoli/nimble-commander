// Copyright (C) 2013-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelData.h"
#include "Log.h"
#include "PanelDataEntriesComparator.h"
#include "PanelDataExternalEntryKey.h"
#include "PanelDataItemVolatileData.h"
#include <Base/DispatchGroup.h>
#include <VFS/VFS.h>
#include <algorithm>
#include <fmt/format.h>
#include <magic_enum.hpp>
#include <numeric>
#include <pstld/pstld.h>
#include <chrono>
#include <cstdio>

namespace nc::panel::data {

namespace {
template <typename... Args>
void PerfLog(fmt::format_string<Args...> _fmt, Args &&..._args) noexcept
{
    try {
        const std::string line = fmt::format(_fmt, std::forward<Args>(_args)...);
        std::fwrite(line.data(), 1, line.size(), stderr);
        std::fputc('\n', stderr);
    } catch( ... ) {
    }
}
} // namespace

// Don't bother with parallelism unless we have at least 10'000 items in a listing
constexpr inline size_t g_ParallelSortThresh = 10'000;
constexpr inline size_t g_FilterChunkSize = 4'096;

static void DoRawSort(const VFSListing &_from, std::vector<unsigned> &_to);

static void BuildSoftFilteringData(const VFSListing &_listing,
                                   std::span<const unsigned> _entries_by_custom_sort,
                                   const TextualFilter &_soft_filtering,
                                   bool _has_hard_text_filtering,
                                   std::vector<unsigned> &_out_soft,
                                   std::vector<QuickSearchHighlight> &_out_highlights);

static void InitAppendedVolatileData(ItemVolatileData &_vd, const VFSListing &_listing, unsigned _index);

static inline SortMode DefaultSortMode()
{
    SortMode mode;
    mode.sep_dirs = true;
    mode.sort = SortMode::SortByName;
    return mode;
}

static int CompareLongEntries(const VFSListing &_a, unsigned _ai, const VFSListing &_b, unsigned _bi) noexcept
{
    const void *const ha = _a.Host(_ai).get();
    const void *const hb = _b.Host(_bi).get();
    if( ha != hb )
        return ha < hb ? -1 : 1;
    const int dc = _a.Directory(_ai).compare(_b.Directory(_bi));
    if( dc != 0 )
        return dc;
    return _a.Filename(_ai).compare(_b.Filename(_bi));
}

static std::vector<unsigned> ProduceSortedIndirectIndicesForListing(const VFSListing &_l)
{
    const unsigned count = _l.Count();
    std::vector<unsigned> indices(count);
    std::ranges::iota(indices, 0);
    auto cmp = [&_l](unsigned _1, unsigned _2) { return CompareLongEntries(_l, _1, _l, _2) < 0; };
    if( count >= 10'000 )
        pstld::sort(indices.begin(), indices.end(), cmp);
    else
        std::ranges::sort(indices, cmp);
    return indices;
}

Model::Model() : m_Listing(VFSListing::EmptyListing()), m_CustomSortMode(DefaultSortMode())
{
}

Model::Model(const Model &) = default;

Model::Model(Model &&) noexcept = default;

Model::~Model() = default;

Model &Model::operator=(const Model &) = default;

Model &Model::operator=(Model &&) noexcept = default;

bool Model::IsLoaded() const noexcept
{
    return m_Listing != VFSListing::EmptyListing();
}

static void InitVolatileDataWithListing(std::vector<ItemVolatileData> &_vd, const VFSListing &_listing)
{
    _vd.clear();
    _vd.resize(_listing.Count());
    for( unsigned i = 0, e = _listing.Count(); i != e; ++i ) {
        if( _listing.IsDir(i) ) {
            if( _listing.HasSize(i) ) {
                const auto sz = _listing.Size(i);
                if( sz != std::numeric_limits<uint64_t>::max() )
                    _vd[i].size = sz;
            }
        }
        else if( _listing.HasSize(i) ) {
            // a listing may simply not carry the sizes
            _vd[i].size = _listing.Size(i);
        }
    }
}

Model::PreparedLoad Model::PrepareLoad(const VFSListingPtr &_listing,
                                       PanelType _type,
                                       struct SortMode _sort_mode,
                                       HardFilter _hard_filtering,
                                       TextualFilter _soft_filtering)
{
    if( !_listing )
        throw std::logic_error("PanelData::PrepareLoad: listing can't be nullptr");

    const auto perf_begin = std::chrono::steady_clock::now();

    // A scratch model lets us reuse the existing sorting/filtering machinery as is - none of these
    // operations depend on the instance they are called on.
    Model scratch;
    scratch.m_Listing = _listing;
    scratch.m_Type = _type;
    scratch.m_CustomSortMode = _sort_mode;
    scratch.m_HardFiltering = std::move(_hard_filtering);
    scratch.m_SoftFiltering = std::move(_soft_filtering);

    InitVolatileDataWithListing(scratch.m_VolatileData, *scratch.m_Listing);
    const auto perf_vd = std::chrono::steady_clock::now();

    scratch.m_HardFiltering.text.OnPanelDataLoad();
    scratch.m_SoftFiltering.OnPanelDataLoad();

    // Both sorts are independent - run them concurrently, exactly like Load() always did
    {
        const base::DispatchGroup exec_group{base::DispatchGroup::High};
        exec_group.Run([&] { DoRawSort(*scratch.m_Listing, scratch.m_EntriesByRawName); });
        exec_group.Run([&] { scratch.DoSortWithHardFiltering(); });
        exec_group.Wait();
    }
    const auto perf_sorted = std::chrono::steady_clock::now();
    scratch.BuildSoftFilteringIndeces();
    const auto perf_filtered = std::chrono::steady_clock::now();
    scratch.RecomputeRawListingStats();
    scratch.UpdateStatictics();
    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        using namespace std::chrono;
        const auto perf_end = steady_clock::now();
        const auto ms = [](auto _from, auto _to) {
            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
        };
        PerfLog("[perf] prepare n={} vd={:.1f}ms sorts={:.1f}ms softfilter={:.1f}ms stats={:.1f}ms "
                "total={:.1f}ms",
                _listing->Count(),
                ms(perf_begin, perf_vd),
                ms(perf_vd, perf_sorted),
                ms(perf_sorted, perf_filtered),
                ms(perf_filtered, perf_end),
                ms(perf_begin, perf_end));
    }

    PreparedLoad prepared;
    prepared.listing = std::move(scratch.m_Listing);
    prepared.type = scratch.m_Type;
    prepared.custom_sort_mode = scratch.m_CustomSortMode;
    prepared.hard_filtering = std::move(scratch.m_HardFiltering);
    prepared.soft_filtering = std::move(scratch.m_SoftFiltering);
    prepared.volatile_data = std::move(scratch.m_VolatileData);
    prepared.entries_by_raw_name = std::move(scratch.m_EntriesByRawName);
    prepared.entries_by_custom_sort = std::move(scratch.m_EntriesByCustomSort);
    prepared.reverse_to_custom_sort = std::move(scratch.m_ReverseToCustomSort);
    prepared.entries_by_soft_filtering = std::move(scratch.m_EntriesBySoftFiltering);
    prepared.highlights = std::move(scratch.m_Highlights);
    prepared.statistics = scratch.m_Stats;
    return prepared;
}

namespace {
struct TransparentStringHash {
    using is_transparent = void;
    using is_avalanching = void;
    [[nodiscard]] uint64_t operator()(std::string_view _sv) const noexcept
    {
        return ankerl::unordered_dense::hash<std::string_view>{}(_sv);
    }
};
struct TransparentStringEq {
    using is_transparent = void;
    [[nodiscard]] bool operator()(std::string_view _lhs, std::string_view _rhs) const noexcept { return _lhs == _rhs; }
};
struct NonUniformSelectionKey {
    const VFSHost *host = nullptr;
    std::string dir;
    std::string name;
    bool operator==(const NonUniformSelectionKey &) const noexcept = default;
};
struct NonUniformSelectionKeyView {
    const VFSHost *host = nullptr;
    std::string_view dir;
    std::string_view name;
};
struct NonUniformSelectionHash {
    using is_transparent = void;
    using is_avalanching = void;
    [[nodiscard]] uint64_t operator()(const NonUniformSelectionKey &_k) const noexcept
    {
        return (*this)(NonUniformSelectionKeyView{.host = _k.host, .dir = _k.dir, .name = _k.name});
    }
    [[nodiscard]] uint64_t operator()(const NonUniformSelectionKeyView &_k) const noexcept
    {
        const uint64_t h1 = ankerl::unordered_dense::hash<const void *>{}(_k.host);
        const uint64_t h2 = ankerl::unordered_dense::hash<std::string_view>{}(_k.dir);
        const uint64_t h3 = ankerl::unordered_dense::hash<std::string_view>{}(_k.name);
        return h1 ^ (h2 * 0x9e3779b97f4a7c15ULL) ^ (h3 * 0xbf58476d1ce4e5b9ULL);
    }
};
struct NonUniformSelectionEq {
    using is_transparent = void;
    [[nodiscard]] bool operator()(const NonUniformSelectionKey &_a, const NonUniformSelectionKey &_b) const noexcept
    {
        return _a == _b;
    }
    [[nodiscard]] bool operator()(const NonUniformSelectionKey &_a, const NonUniformSelectionKeyView &_b) const noexcept
    {
        return _a.host == _b.host && _a.dir == _b.dir && _a.name == _b.name;
    }
    [[nodiscard]] bool operator()(const NonUniformSelectionKeyView &_a, const NonUniformSelectionKey &_b) const noexcept
    {
        return _a.host == _b.host && _a.dir == _b.dir && _a.name == _b.name;
    }
};
} // namespace

void Model::InstallLoad(PreparedLoad &&_prepared)
{
    assert(dispatch_is_main_queue()); // STA api design

    // For non-reload loads (e.g. navigating to a new directory), apply OnPanelDataLoad() to live
    // text filters before comparing against _prepared so a clear_on_new_listing QuickSearch filter
    // does not falsely trigger need_reapply_sort_or_filter and leak into the new directory.
    if( !_prepared.is_reload && _prepared.preserve_current_view_state ) {
        m_HardFiltering.text.OnPanelDataLoad();
        m_SoftFiltering.OnPanelDataLoad();
    }

    // If a background PrepareLoad()/PrepareReload() ran while the user changed sort/filter or
    // selection on the main thread, preserve the newer main-thread state rather than clobbering it.
    const bool need_reapply_live_selection =
        _prepared.is_reload && _prepared.reloaded_from_selection_generation != m_SelectionMutationCounter &&
        m_Listing != nullptr && _prepared.listing != nullptr;
    const bool need_reapply_sort_or_filter =
        (_prepared.is_reload || _prepared.preserve_current_view_state) &&
        (m_CustomSortMode != _prepared.custom_sort_mode || m_HardFiltering != _prepared.hard_filtering ||
         m_SoftFiltering != _prepared.soft_filtering);

    ankerl::unordered_dense::set<std::string, TransparentStringHash, TransparentStringEq> live_uniform_keys;
    ankerl::unordered_dense::set<NonUniformSelectionKey, NonUniformSelectionHash, NonUniformSelectionEq>
        live_nonuniform_keys;
    bool live_uniform = false;
    if( need_reapply_live_selection ) {
        live_uniform = m_Listing->IsUniform() && _prepared.listing->IsUniform();
        const unsigned cur_count = m_Listing->Count();
        for( unsigned i = 0; i != cur_count && i < m_VolatileData.size(); ++i ) {
            if( !m_VolatileData[i].is_selected() || m_Listing->IsDotDot(i) )
                continue;
            if( live_uniform ) {
                live_uniform_keys.emplace(m_Listing->Filename(i));
            }
            else {
                live_nonuniform_keys.emplace(NonUniformSelectionKey{
                    .host = m_Listing->Host(i).get(),
                    .dir = std::string{m_Listing->Directory(i)},
                    .name = std::string{m_Listing->Filename(i)},
                });
            }
        }
    }

    m_Incomplete = false;
    m_CalculatedSizesGeneration = 0;
    m_Listing = std::move(_prepared.listing);
    m_Type = _prepared.type;
    if( !need_reapply_sort_or_filter ) {
        m_CustomSortMode = _prepared.custom_sort_mode;
        m_HardFiltering = std::move(_prepared.hard_filtering);
        m_SoftFiltering = std::move(_prepared.soft_filtering);
    }
    m_VolatileData = std::move(_prepared.volatile_data);
    m_EntriesByRawName = std::move(_prepared.entries_by_raw_name);
    m_EntriesByCustomSort = std::move(_prepared.entries_by_custom_sort);
    m_ReverseToCustomSort = std::move(_prepared.reverse_to_custom_sort);
    m_EntriesBySoftFiltering = std::move(_prepared.entries_by_soft_filtering);
    m_Highlights = std::move(_prepared.highlights);
    m_Stats = _prepared.statistics;
    m_CachedRawRegFilesAmount = m_Stats.raw_reg_files_amount;
    m_CachedBytesInRawRegFiles = m_Stats.bytes_in_raw_reg_files;

    // Re-apply sort/hard-filter BEFORE re-applying live selection so newly unhidden items get
    // is_shown() == true before live selections are mapped onto them.
    if( need_reapply_sort_or_filter )
        DoSortWithHardFiltering();

    if( need_reapply_live_selection ) {
        const bool any_live_selected = live_uniform ? !live_uniform_keys.empty() : !live_nonuniform_keys.empty();
        if( !any_live_selected ) {
            if( m_Stats.selected_entries_amount != 0 ) {
                for( auto &vd : m_VolatileData )
                    vd.toggle_selected(false);
            }
        }
        else {
            const unsigned new_count = m_Listing->Count();
            for( unsigned i = 0; i != new_count && i < m_VolatileData.size(); ++i ) {
                if( m_Listing->IsDotDot(i) || !m_VolatileData[i].is_shown() ) {
                    m_VolatileData[i].toggle_selected(false);
                    continue;
                }
                bool selected = false;
                if( live_uniform ) {
                    selected = live_uniform_keys.contains(m_Listing->Filename(i));
                }
                else {
                    selected = live_nonuniform_keys.contains(NonUniformSelectionKeyView{
                        .host = m_Listing->Host(i).get(),
                        .dir = m_Listing->Directory(i),
                        .name = m_Listing->Filename(i),
                    });
                }
                m_VolatileData[i].toggle_selected(selected);
            }
        }
    }

    if( need_reapply_sort_or_filter ) {
        ClearSelectedFlagsFromHiddenElements();
        BuildSoftFilteringIndeces();
        UpdateStatictics();
    }
    else if( need_reapply_live_selection ) {
        UpdateStatictics();
    }
}

bool Model::IsIncomplete() const noexcept
{
    return m_Incomplete;
}

void Model::SetIncomplete(bool _incomplete) noexcept
{
    m_Incomplete = _incomplete;
}

void Model::Load(const VFSListingPtr &_listing, PanelType _type)
{
    assert(dispatch_is_main_queue()); // STA api design

    if( !_listing )
        throw std::logic_error("PanelData::Load: listing can't be nullptr");

    Log::Info("Loading {} listing, {} entries, {}",
              magic_enum::enum_name(_type),
              _listing->Count(),
              _listing->IsUniform() ? _listing->Directory().c_str() : "N/A");

    InstallLoad(PrepareLoad(_listing, _type, m_CustomSortMode, m_HardFiltering, m_SoftFiltering));
}

namespace {

void BuildPatchedData(const VFSListing &_old_listing,
                      std::span<const ItemVolatileData> _old_vd,
                      std::span<const unsigned> _old_by_raw_name,
                      std::span<const unsigned> _old_by_custom_sort,
                      std::span<const QuickSearchHighlight> _old_highlights,
                      const VFSListing &_new_listing,
                      std::span<const unsigned> _removed_old_indices,
                      const unsigned _appended_count,
                      const SortMode _sort_mode,
                      const HardFilter &_hard_filtering,
                      const TextualFilter &_soft_filtering,
                      std::optional<std::pair<int32_t, int64_t>> _old_raw_reg_stats,
                      std::vector<ItemVolatileData> &_out_vd,
                      std::vector<unsigned> &_out_by_raw_name,
                      std::vector<unsigned> &_out_by_custom_sort,
                      std::vector<unsigned> &_out_reverse_to_custom_sort,
                      std::vector<unsigned> &_out_by_soft_filtering,
                      std::vector<QuickSearchHighlight> &_out_highlights,
                      Statistics &_out_stats,
                      int32_t &_out_cached_raw_reg_files,
                      int64_t &_out_cached_bytes_in_raw_reg_files)
{
    const unsigned old_count = _old_listing.Count();
    const unsigned new_count = _new_listing.Count();
    assert(new_count == old_count - static_cast<unsigned>(_removed_old_indices.size()) + _appended_count);
    if( new_count != old_count - static_cast<unsigned>(_removed_old_indices.size()) + _appended_count )
        throw std::logic_error("Model::ApplyPatchedListing: listing doesn't match the patch");

    // old raw index -> new raw index, or 'invalid' for the dropped entries
    constexpr unsigned invalid = std::numeric_limits<unsigned>::max();
    std::vector<unsigned> old_to_new(old_count, invalid);
    {
        size_t removed_pos = 0;
        unsigned new_index = 0;
        for( unsigned old_index = 0; old_index != old_count; ++old_index ) {
            if( removed_pos < _removed_old_indices.size() && _removed_old_indices[removed_pos] == old_index ) {
                ++removed_pos;
                continue;
            }
            old_to_new[old_index] = new_index++;
        }
        assert(new_index + _appended_count == new_count);
    }

    // volatile data: keep everything that survives and add fresh entries for the appended ones
    _out_vd.resize(new_count);
    for( unsigned old_index = 0; old_index != old_count; ++old_index ) {
        const unsigned new_index = old_to_new[old_index];
        if( new_index != invalid )
            _out_vd[new_index] = _old_vd[old_index];
    }
    for( unsigned i = new_count - _appended_count; i != new_count; ++i )
        InitAppendedVolatileData(_out_vd[i], _new_listing, i);

    const auto build_raw_name = [&] {
        std::vector<unsigned> retained;
        retained.reserve(new_count);
        for( const unsigned old_index : _old_by_raw_name ) {
            const unsigned new_index = old_to_new[old_index];
            if( new_index != invalid )
                retained.emplace_back(new_index);
        }
        const auto name_less = [&](unsigned _lhs, unsigned _rhs) {
            return _new_listing.Filename(_lhs) < _new_listing.Filename(_rhs);
        };
        std::vector<unsigned> appended_by_name;
        appended_by_name.reserve(_appended_count);
        for( unsigned i = new_count - _appended_count; i != new_count; ++i )
            appended_by_name.emplace_back(i);
        SortListingEntriesByRawName(appended_by_name, _new_listing, appended_by_name.size() >= g_ParallelSortThresh);

        std::vector<unsigned> merged;
        merged.reserve(new_count);
        size_t existing_pos = 0;
        size_t appended_pos = 0;
        while( existing_pos < retained.size() && appended_pos < appended_by_name.size() ) {
            const unsigned existing = retained[existing_pos];
            const unsigned appended = appended_by_name[appended_pos];
            if( name_less(existing, appended) )
                merged.emplace_back(retained[existing_pos++]);
            else
                merged.emplace_back(appended_by_name[appended_pos++]);
        }
        merged.insert(merged.end(), retained.begin() + existing_pos, retained.end());
        merged.insert(merged.end(), appended_by_name.begin() + appended_pos, appended_by_name.end());
        _out_by_raw_name = std::move(merged);
    };

    const auto build_custom_and_reverse = [&] {
        std::vector<unsigned> retained;
        retained.reserve(new_count);
        for( const unsigned old_index : _old_by_custom_sort ) {
            const unsigned new_index = old_to_new[old_index];
            if( new_index != invalid )
                retained.emplace_back(new_index);
        }

        const bool show_hidden = _hard_filtering.show_hidden;
        const bool has_hard_text = _hard_filtering.text.IsFiltering();
        const bool preserve_hard_highlights = has_hard_text && _hard_filtering.text.hightlight_results &&
                                              !(_soft_filtering.IsFiltering() && _soft_filtering.hightlight_results);
        _out_highlights.clear();
        if( preserve_hard_highlights ) {
            for( unsigned old_index = 0; old_index != old_count && old_index < _old_highlights.size(); ++old_index ) {
                const unsigned new_index = old_to_new[old_index];
                if( new_index != invalid && !_old_highlights[old_index].empty() ) {
                    if( _out_highlights.size() != new_count )
                        _out_highlights.resize(new_count);
                    _out_highlights[new_index] = _old_highlights[old_index];
                }
            }
        }
        const PreparedTextualFilter prepared_hard{_hard_filtering.text};
        const auto visible = [&](unsigned _i) {
            if( !show_hidden && _new_listing.IsHidden(_i) )
                return false;
            if( !has_hard_text )
                return true;
            QuickSearchHighlight hl;
            if( !prepared_hard.IsValidListingItem(_new_listing, _i, hl) )
                return false;
            if( preserve_hard_highlights && !hl.empty() ) {
                if( _out_highlights.size() != new_count )
                    _out_highlights.resize(new_count);
                _out_highlights[_i] = hl;
            }
            return true;
        };

        if( _sort_mode.sort != SortMode::SortNoSort ) {
            const size_t dotdot_prefix = (!retained.empty() && _new_listing.IsDotDot(retained.front())) ? 1 : 0;
            std::vector<unsigned> appended_sorted;
            appended_sorted.reserve(_appended_count);
            for( unsigned i = new_count - _appended_count; i != new_count; ++i ) {
                const bool vis = visible(i);
                _out_vd[i].toggle_shown(vis);
                if( vis )
                    appended_sorted.emplace_back(i);
            }
            SortListingEntries(
                appended_sorted, _new_listing, _out_vd, _sort_mode, appended_sorted.size() >= g_ParallelSortThresh);

            const IndirectListingComparator cmp{_new_listing, _out_vd, _sort_mode};
            std::vector<unsigned> merged;
            merged.reserve(retained.size() + appended_sorted.size());
            merged.insert(merged.end(), retained.begin(), retained.begin() + dotdot_prefix);
            size_t existing_pos = dotdot_prefix;
            size_t appended_pos = 0;
            while( existing_pos < retained.size() && appended_pos < appended_sorted.size() ) {
                const unsigned existing = retained[existing_pos];
                const unsigned appended = appended_sorted[appended_pos];
                if( cmp(existing, appended) )
                    merged.emplace_back(retained[existing_pos++]);
                else
                    merged.emplace_back(appended_sorted[appended_pos++]);
            }
            merged.insert(merged.end(), retained.begin() + existing_pos, retained.end());
            merged.insert(merged.end(), appended_sorted.begin() + appended_pos, appended_sorted.end());
            _out_by_custom_sort = std::move(merged);
        }
        else {
            for( unsigned i = new_count - _appended_count; i != new_count; ++i ) {
                const bool vis = visible(i);
                _out_vd[i].toggle_shown(vis);
                if( vis )
                    retained.emplace_back(i);
            }
            _out_by_custom_sort = std::move(retained);
        }

        _out_reverse_to_custom_sort.resize(new_count);
        std::ranges::fill(_out_reverse_to_custom_sort, invalid);
        for( unsigned i = 0, e = static_cast<unsigned>(_out_by_custom_sort.size()); i != e; ++i ) {
            const unsigned raw_index = _out_by_custom_sort[i];
            assert(raw_index < new_count);
            _out_reverse_to_custom_sort[raw_index] = i;
        }
    };

    if( new_count >= g_ParallelSortThresh ) {
        const base::DispatchGroup exec_group{base::DispatchGroup::High};
        exec_group.Run(build_raw_name);
        exec_group.Run(build_custom_and_reverse);
        exec_group.Wait();
    }
    else {
        build_raw_name();
        build_custom_and_reverse();
    }

    BuildSoftFilteringData(_new_listing,
                           _out_by_custom_sort,
                           _soft_filtering,
                           _hard_filtering.text.IsFiltering() && _hard_filtering.text.hightlight_results,
                           _out_by_soft_filtering,
                           _out_highlights);

    // Statistics: update raw file counts incrementally when cached base stats are provided.
    _out_stats = Statistics{};
    _out_stats.total_entries_amount = static_cast<int32_t>(new_count);
    if( new_count > 0 && _new_listing.IsDotDot(0) )
        _out_stats.total_entries_amount--;

    if( _old_raw_reg_stats ) {
        int32_t raw_reg_count = _old_raw_reg_stats->first;
        int64_t raw_reg_bytes = _old_raw_reg_stats->second;
        for( const unsigned old_idx : _removed_old_indices ) {
            if( _old_listing.IsReg(old_idx) ) {
                --raw_reg_count;
                raw_reg_bytes -= static_cast<int64_t>(_old_listing.Size(old_idx));
            }
        }
        for( unsigned i = new_count - _appended_count; i != new_count; ++i ) {
            if( _new_listing.IsReg(i) ) {
                ++raw_reg_count;
                raw_reg_bytes += static_cast<int64_t>(_new_listing.Size(i));
            }
        }
        _out_cached_raw_reg_files = std::max<int32_t>(0, raw_reg_count);
        _out_cached_bytes_in_raw_reg_files = std::max<int64_t>(0, raw_reg_bytes);
    }
    else {
        int32_t raw_reg_count = 0;
        int64_t raw_reg_bytes = 0;
        for( unsigned i = 0; i != new_count; ++i ) {
            if( _new_listing.IsReg(i) ) {
                ++raw_reg_count;
                raw_reg_bytes += static_cast<int64_t>(_new_listing.Size(i));
            }
        }
        _out_cached_raw_reg_files = raw_reg_count;
        _out_cached_bytes_in_raw_reg_files = raw_reg_bytes;
    }
    _out_stats.raw_reg_files_amount = _out_cached_raw_reg_files;
    _out_stats.bytes_in_raw_reg_files = _out_cached_bytes_in_raw_reg_files;

    for( const unsigned n : _out_by_custom_sort ) {
        const auto &vd = _out_vd[n];
        if( vd.is_selected() ) {
            _out_stats.bytes_in_selected_entries += vd.is_size_calculated() ? static_cast<int64_t>(vd.size) : 0;
            _out_stats.selected_entries_amount++;
            if( _new_listing.IsDir(n) )
                _out_stats.selected_dirs_amount++;
            else
                _out_stats.selected_reg_amount++;
        }
    }
}

} // namespace

void Model::ApplyPatchedListing(const VFSListingPtr &_listing,
                                std::span<const unsigned> _removed_old_indices,
                                unsigned _appended_count)
{
    assert(dispatch_is_main_queue());
    assert(_listing);
    assert(_listing->IsUniform());
    assert(m_Listing && m_Listing->IsUniform());

    const unsigned old_count = m_Listing->Count();
    const unsigned new_count = _listing->Count();
    assert(new_count == old_count - static_cast<unsigned>(_removed_old_indices.size()) + _appended_count);
    if( new_count != old_count - static_cast<unsigned>(_removed_old_indices.size()) + _appended_count )
        throw std::logic_error("Model::ApplyPatchedListing: listing doesn't match the patch");

    if( _removed_old_indices.empty() ) {
        // An append-only patch keeps every retained entry at its old raw index, so it can be applied
        // in linear time instead of rebuilding all the mappings.
        ApplyAppendedListing(_listing, _appended_count);
        return;
    }

    std::vector<ItemVolatileData> new_vd;
    std::vector<unsigned> new_by_raw_name;
    std::vector<unsigned> new_by_custom_sort;
    std::vector<unsigned> new_reverse_to_custom_sort;
    std::vector<unsigned> new_by_soft_filtering;
    std::vector<QuickSearchHighlight> new_highlights;
    Statistics new_stats;
    int32_t new_cached_raw_reg_files = 0;
    int64_t new_cached_bytes_in_raw_reg_files = 0;

    BuildPatchedData(*m_Listing,
                     m_VolatileData,
                     m_EntriesByRawName,
                     m_EntriesByCustomSort,
                     m_Highlights,
                     *_listing,
                     _removed_old_indices,
                     _appended_count,
                     m_CustomSortMode,
                     m_HardFiltering,
                     m_SoftFiltering,
                     std::pair{m_CachedRawRegFilesAmount, m_CachedBytesInRawRegFiles},
                     new_vd,
                     new_by_raw_name,
                     new_by_custom_sort,
                     new_reverse_to_custom_sort,
                     new_by_soft_filtering,
                     new_highlights,
                     new_stats,
                     new_cached_raw_reg_files,
                     new_cached_bytes_in_raw_reg_files);

    m_Listing = _listing;
    m_VolatileData = std::move(new_vd);
    m_EntriesByRawName = std::move(new_by_raw_name);
    m_EntriesByCustomSort = std::move(new_by_custom_sort);
    m_ReverseToCustomSort = std::move(new_reverse_to_custom_sort);
    m_EntriesBySoftFiltering = std::move(new_by_soft_filtering);
    m_Highlights = std::move(new_highlights);
    m_Stats = new_stats;
    m_CachedRawRegFilesAmount = new_cached_raw_reg_files;
    m_CachedBytesInRawRegFiles = new_cached_bytes_in_raw_reg_files;
}

Model::PatchSnapshot Model::SnapshotForPatch() const
{
    PatchSnapshot snapshot;
    snapshot.listing = m_Listing;
    snapshot.type = m_Type;
    snapshot.sort_mode = m_CustomSortMode;
    snapshot.hard_filtering = m_HardFiltering;
    snapshot.soft_filtering = m_SoftFiltering;
    snapshot.volatile_data = m_VolatileData;
    snapshot.entries_by_raw_name = m_EntriesByRawName;
    snapshot.entries_by_custom_sort = m_EntriesByCustomSort;
    snapshot.highlights = m_Highlights;
    snapshot.cached_raw_reg_files_amount = m_CachedRawRegFilesAmount;
    snapshot.cached_bytes_in_raw_reg_files = m_CachedBytesInRawRegFiles;
    snapshot.has_cached_raw_stats = true;
    snapshot.selection_generation = m_SelectionMutationCounter;
    snapshot.calculated_sizes_generation = m_CalculatedSizesGeneration;
    return snapshot;
}

Model::PreparedPatch Model::PreparePatch(const VFSListingPtr &_listing,
                                         std::span<const unsigned> _removed_old_indices,
                                         unsigned _appended_count,
                                         PatchSnapshot &&_snapshot)
{
    if( !_listing || !_snapshot.listing )
        throw std::logic_error("Model::PreparePatch: listing can't be nullptr");
    if( !_listing->IsUniform() || !_snapshot.listing->IsUniform() )
        throw std::logic_error("Model::PreparePatch: listings must be uniform");

    PreparedPatch prepared;
    prepared.base_listing = _snapshot.listing;
    prepared.listing = _listing;
    prepared.removed_old_indices.assign(_removed_old_indices.begin(), _removed_old_indices.end());
    prepared.appended_count = _appended_count;
    prepared.type = _snapshot.type;
    prepared.sort_mode = _snapshot.sort_mode;
    prepared.hard_filtering = _snapshot.hard_filtering;
    prepared.soft_filtering = _snapshot.soft_filtering;
    prepared.base_selection_generation = _snapshot.selection_generation;
    prepared.base_calculated_sizes_generation = _snapshot.calculated_sizes_generation;

    const std::optional<std::pair<int32_t, int64_t>> old_raw_stats =
        _snapshot.has_cached_raw_stats
            ? std::optional<std::pair<int32_t, int64_t>>{std::pair{_snapshot.cached_raw_reg_files_amount,
                                                                   _snapshot.cached_bytes_in_raw_reg_files}}
            : std::nullopt;

    BuildPatchedData(*_snapshot.listing,
                     _snapshot.volatile_data,
                     _snapshot.entries_by_raw_name,
                     _snapshot.entries_by_custom_sort,
                     _snapshot.highlights,
                     *_listing,
                     _removed_old_indices,
                     _appended_count,
                     _snapshot.sort_mode,
                     _snapshot.hard_filtering,
                     _snapshot.soft_filtering,
                     old_raw_stats,
                     prepared.volatile_data,
                     prepared.entries_by_raw_name,
                     prepared.entries_by_custom_sort,
                     prepared.reverse_to_custom_sort,
                     prepared.entries_by_soft_filtering,
                     prepared.highlights,
                     prepared.statistics,
                     prepared.cached_raw_reg_files_amount,
                     prepared.cached_bytes_in_raw_reg_files);

    return prepared;
}

bool Model::InstallPreparedPatch(PreparedPatch &&_prepared)
{
    assert(dispatch_is_main_queue());
    if( !_prepared.listing || m_Listing != _prepared.base_listing || m_Type != _prepared.type )
        return false;

    const unsigned old_count = m_Listing->Count();
    const unsigned new_count = _prepared.listing->Count();
    if( _prepared.removed_old_indices.size() > old_count ||
        new_count !=
            old_count - static_cast<unsigned>(_prepared.removed_old_indices.size()) + _prepared.appended_count ||
        m_VolatileData.size() != old_count || _prepared.volatile_data.size() != new_count )
        return false;

    // Validate removed indices before compacting live volatile data.
    unsigned prev_rem = 0;
    for( size_t i = 0; i != _prepared.removed_old_indices.size(); ++i ) {
        const unsigned rem = _prepared.removed_old_indices[i];
        if( rem >= old_count || (i > 0 && rem <= prev_rem) )
            return false;
        prev_rem = rem;
    }

    const bool selection_or_sizes_changed = m_SelectionMutationCounter != _prepared.base_selection_generation ||
                                            m_CalculatedSizesGeneration != _prepared.base_calculated_sizes_generation;
    const bool sizes_changed = m_CalculatedSizesGeneration != _prepared.base_calculated_sizes_generation;
    const bool hard_filter_changed = (m_HardFiltering != _prepared.hard_filtering);
    const bool sort_mode_changed = (m_CustomSortMode != _prepared.sort_mode);
    const bool soft_filter_changed = (m_SoftFiltering != _prepared.soft_filtering);

    // Always compact surviving entries from the live m_VolatileData so main-thread mutations to
    // icon slots, drag highlights, selections, or calculated sizes made while PreparePatch ran
    // off-thread are never lost. BuildPatchedData preserves is_shown() for surviving entries, and
    // if hard_filter_changed is true DoSortWithHardFiltering() recomputes it below.
    {
        unsigned old_cursor = 0;
        unsigned new_cursor = 0;
        for( const unsigned rem : _prepared.removed_old_indices ) {
            if( rem > old_cursor ) {
                const unsigned span_len = rem - old_cursor;
                std::copy(m_VolatileData.begin() + old_cursor,
                          m_VolatileData.begin() + rem,
                          _prepared.volatile_data.begin() + new_cursor);
                new_cursor += span_len;
            }
            old_cursor = rem + 1;
        }
        if( old_cursor < old_count ) {
            std::copy(m_VolatileData.begin() + old_cursor,
                      m_VolatileData.end(),
                      _prepared.volatile_data.begin() + new_cursor);
        }
    }

    m_Listing = std::move(_prepared.listing);
    m_VolatileData = std::move(_prepared.volatile_data);
    m_EntriesByRawName = std::move(_prepared.entries_by_raw_name);
    m_EntriesByCustomSort = std::move(_prepared.entries_by_custom_sort);
    m_ReverseToCustomSort = std::move(_prepared.reverse_to_custom_sort);
    m_EntriesBySoftFiltering = std::move(_prepared.entries_by_soft_filtering);
    m_Highlights = std::move(_prepared.highlights);
    m_Stats = _prepared.statistics;
    m_CachedRawRegFilesAmount = _prepared.cached_raw_reg_files_amount;
    m_CachedBytesInRawRegFiles = _prepared.cached_bytes_in_raw_reg_files;

    if( hard_filter_changed ) {
        DoSortWithHardFiltering();
        ClearSelectedFlagsFromHiddenElements();
        BuildSoftFilteringIndeces();
        UpdateStatictics();
    }
    else {
        const bool need_resort =
            sort_mode_changed || (sizes_changed && (m_CustomSortMode.sort == SortMode::SortBySize ||
                                                    m_CustomSortMode.sort == SortMode::SortBySizeRev));
        if( need_resort ) {
            if( m_CustomSortMode.sort == SortMode::SortNoSort ) {
                if( m_EntriesByCustomSort.size() > 1 ) {
                    if( m_EntriesByCustomSort.size() >= g_ParallelSortThresh )
                        pstld::sort(m_EntriesByCustomSort.begin(), m_EntriesByCustomSort.end());
                    else
                        std::ranges::sort(m_EntriesByCustomSort);
                }
                m_ReverseToCustomSort.clear();
            }
            else {
                SortCustomEntries();
            }
        }
        if( soft_filter_changed && !(m_SoftFiltering.IsFiltering() && m_SoftFiltering.hightlight_results) &&
            (_prepared.soft_filtering.IsFiltering() && _prepared.soft_filtering.hightlight_results) &&
            m_HardFiltering.text.IsFiltering() && m_HardFiltering.text.hightlight_results ) {
            ResetHighlights();
            const PreparedTextualFilter prepared_hard{m_HardFiltering.text};
            for( const unsigned raw_index : m_EntriesByCustomSort ) {
                QuickSearchHighlight hl;
                if( prepared_hard.IsValidListingItem(*m_Listing, raw_index, hl) && !hl.empty() )
                    SetHighlightForRawIndex(raw_index, hl);
            }
        }
        if( need_resort || soft_filter_changed )
            BuildSoftFilteringIndeces();
        if( selection_or_sizes_changed )
            UpdateStatictics();
    }

    return true;
}

static void UpdateWithExisingVD(ItemVolatileData &_new_vd, const ItemVolatileData &_ex_vd)
{
    if( _new_vd.size == ItemVolatileData::invalid_size ) {
        _new_vd = _ex_vd;
    }
    else {
        const auto sz = _new_vd.size;
        _new_vd = _ex_vd;
        _new_vd.size = sz;
    }
}

Model::ReloadSnapshot Model::SnapshotForReload() const
{
    ReloadSnapshot snapshot;
    snapshot.listing = m_Listing;
    snapshot.volatile_data = m_VolatileData;
    snapshot.entries_by_raw_name = m_EntriesByRawName;
    snapshot.sort_mode = m_CustomSortMode;
    snapshot.hard_filtering = m_HardFiltering;
    snapshot.soft_filtering = m_SoftFiltering;
    snapshot.type = m_Type;
    snapshot.selection_generation = m_SelectionMutationCounter;
    return snapshot;
}

Model::PreparedLoad Model::PrepareReload(const VFSListingPtr &_listing, ReloadSnapshot &&_snapshot)
{
    if( !_listing )
        throw std::logic_error("PanelData::PrepareReload: listing can't be nullptr");

    const auto perf_begin = std::chrono::steady_clock::now();

    // A scratch model carries the previous state, so that the merging logic below can run as is.
    Model scratch;
    scratch.m_Listing = std::move(_snapshot.listing);
    scratch.m_VolatileData = std::move(_snapshot.volatile_data);
    scratch.m_EntriesByRawName = std::move(_snapshot.entries_by_raw_name);
    scratch.m_CustomSortMode = _snapshot.sort_mode;
    scratch.m_HardFiltering = std::move(_snapshot.hard_filtering);
    scratch.m_SoftFiltering = std::move(_snapshot.soft_filtering);
    scratch.m_Type = _snapshot.type;
    if( !scratch.m_Listing )
        throw std::logic_error("PanelData::PrepareReload: no previous listing");

    // sort new entries by raw c name for sync-swapping needs
    std::vector<unsigned> dirbyrawcname;
    DoRawSort(*_listing, dirbyrawcname);

    std::vector<ItemVolatileData> new_vd;
    InitVolatileDataWithListing(new_vd, *_listing);

    if( _listing->IsUniform() && scratch.m_Listing->IsUniform() ) {
        // transfer custom data to new array using sorted indeces arrays based in raw C filename.
        // assumes that there can't be more than one file with same filenamr
        unsigned dst_i = 0;
        const unsigned dst_e = _listing->Count();
        unsigned src_i = 0;
        const unsigned src_e = scratch.m_Listing->Count();
        for( ; src_i != src_e && dst_i != dst_e; ++src_i ) {
            const int src = scratch.m_EntriesByRawName[src_i];
        check:
            const int dst = dirbyrawcname[dst_i];
            const int cmp = scratch.m_Listing->Filename(src).compare(_listing->Filename(dst));
            if( cmp == 0 ) {

                //                new_vd[ dst ] = m_VolatileData[ src ];
                UpdateWithExisingVD(new_vd[dst], scratch.m_VolatileData[src]);

                ++dst_i; // check this! we assume that normal directory can't hold
                         // two files with a same name
            }
            else if( cmp > 0 ) {
                dst_i++;
                if( dst_i == dst_e )
                    break;
                goto check;
            }
        }
    }
    else if( !_listing->IsUniform() && !scratch.m_Listing->IsUniform() ) {
        const auto &src_listing = *scratch.m_Listing;
        const auto &dst_listing = *_listing;
        auto src_ind = ProduceSortedIndirectIndicesForListing(src_listing);
        auto dst_ind = ProduceSortedIndirectIndicesForListing(dst_listing);

        unsigned dst_i = 0;
        const unsigned dst_e = static_cast<unsigned>(dst_ind.size());
        unsigned src_i = 0;
        const unsigned src_e = static_cast<unsigned>(src_ind.size());
        for( ; src_i != src_e && dst_i != dst_e; ++src_i ) {
            const unsigned src = src_ind[src_i];
            while( dst_i != dst_e ) {
                const unsigned dst = dst_ind[dst_i];
                const int cmp = CompareLongEntries(src_listing, src, dst_listing, dst);
                if( cmp == 0 ) {
                    UpdateWithExisingVD(new_vd[dst], scratch.m_VolatileData[src]);
                    ++dst_i;
                    break;
                }
                if( cmp > 0 ) {
                    ++dst_i;
                    continue;
                }
                break;
            }
        }
    }
    else
        throw std::invalid_argument("PanelData::PrepareReload: incompatible listing type!");

    // put a new data in a place
    scratch.m_Listing = _listing;
    scratch.m_VolatileData = std::move(new_vd);
    scratch.m_EntriesByRawName = std::move(dirbyrawcname);

    // now sort our new data with custom sortings
    scratch.DoSortWithHardFiltering();
    const auto perf_sorted = std::chrono::steady_clock::now();
    scratch.BuildSoftFilteringIndeces();
    scratch.RecomputeRawListingStats();
    scratch.UpdateStatictics();
    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        using namespace std::chrono;
        const auto ms = [](auto _from, auto _to) {
            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
        };
        PerfLog("[perf] prepare.reload n={} sort+merge={:.1f}ms rest={:.1f}ms",
                _listing->Count(),
                ms(perf_begin, perf_sorted),
                ms(perf_sorted, steady_clock::now()));
    }

    PreparedLoad prepared;
    prepared.listing = std::move(scratch.m_Listing);
    prepared.type = scratch.m_Type;
    prepared.custom_sort_mode = scratch.m_CustomSortMode;
    prepared.hard_filtering = std::move(scratch.m_HardFiltering);
    prepared.soft_filtering = std::move(scratch.m_SoftFiltering);
    prepared.volatile_data = std::move(scratch.m_VolatileData);
    prepared.entries_by_raw_name = std::move(scratch.m_EntriesByRawName);
    prepared.entries_by_custom_sort = std::move(scratch.m_EntriesByCustomSort);
    prepared.reverse_to_custom_sort = std::move(scratch.m_ReverseToCustomSort);
    prepared.entries_by_soft_filtering = std::move(scratch.m_EntriesBySoftFiltering);
    prepared.highlights = std::move(scratch.m_Highlights);
    prepared.statistics = scratch.m_Stats;
    prepared.is_reload = true;
    prepared.reloaded_from_selection_generation = _snapshot.selection_generation;
    return prepared;
}

void Model::ReLoad(const VFSListingPtr &_listing)
{
    assert(dispatch_is_main_queue()); // STA api design

    Log::Info("ReLoading listing, {} entries, {}",
              _listing->Count(),
              _listing->IsUniform() ? _listing->Directory().c_str() : "N/A");

    InstallLoad(PrepareReload(_listing, SnapshotForReload()));
}

const std::shared_ptr<VFSHost> &Model::Host() const
{
    if( !m_Listing->HasCommonHost() )
        throw std::logic_error("PanelData::Host was called with no common host in listing");
    return m_Listing->Host(0);
}

const VFSListing &Model::Listing() const noexcept
{
    return *m_Listing;
}

const VFSListingPtr &Model::ListingPtr() const noexcept
{
    return m_Listing;
}

Model::PanelType Model::Type() const noexcept
{
    return m_Type;
}

const std::vector<unsigned> &Model::SortedDirectoryEntries() const noexcept
{
    return m_EntriesByCustomSort;
}

ItemVolatileData &Model::VolatileDataAtRawPosition(int _pos)
{
    const size_t pos = _pos;
    if( pos >= m_VolatileData.size() ) // assuming we won't have more than 2^31 elements
        throw std::out_of_range("PanelData::VolatileDataAtRawPosition: index can't be out of range");

    return m_VolatileData[pos];
}

const ItemVolatileData &Model::VolatileDataAtRawPosition(int _pos) const
{
    const size_t pos = _pos;
    if( pos >= m_VolatileData.size() ) // assuming we won't have more than 2^31 elements
        throw std::out_of_range("PanelData::VolatileDataAtRawPosition: index can't be out of range");

    return m_VolatileData[pos];
}

ItemVolatileData &Model::VolatileDataAtSortPosition(int _pos)
{
    return VolatileDataAtRawPosition(RawIndexForSortIndex(_pos));
}

const ItemVolatileData &Model::VolatileDataAtSortPosition(int _pos) const
{
    return VolatileDataAtRawPosition(RawIndexForSortIndex(_pos));
}

std::string Model::FullPathForEntry(int _raw_index) const
{
    if( _raw_index < 0 || _raw_index >= static_cast<int>(m_Listing->Count()) )
        return "";

    const auto entry = m_Listing->Item(_raw_index);
    if( !entry.IsDotDot() )
        return entry.Path();
    else {
        auto t = entry.Directory();
        const auto i = t.rfind('/');
        if( i == 0 )
            t.resize(i + 1);
        else if( i != std::string::npos )
            t.resize(i);
        return t;
    }
}

int Model::RawIndexForName(std::string_view _filename) const noexcept
{
    assert(m_EntriesByRawName.size() == m_Listing->Count()); // consistency check

    if( _filename.empty() )
        return -1; // can't handle empty filenames

    const auto listing = m_Listing.get();
    assert(listing != nullptr);

    // performing binary search on m_EntriesByRawName
    const auto begin = m_EntriesByRawName.begin();
    const auto end = m_EntriesByRawName.end();
    const auto i = std::lower_bound(
        begin, end, _filename, [listing](unsigned _i, std::string_view _s) { return listing->Filename(_i) < _s; });
    if( i < end && listing->Filename(*i) == _filename )
        return *i;

    return -1;
}

std::span<const unsigned> Model::RawIndicesForName(std::string_view _filename) const noexcept
{
    assert(m_EntriesByRawName.size() == m_Listing->Count()); // consistency check

    if( _filename.empty() )
        return {};

    struct Cmp {
        const VFSListing *listing;
        bool operator()(unsigned _i, std::string_view _s) const noexcept { return listing->Filename(_i) < _s; }
        bool operator()(std::string_view _s, unsigned _i) const noexcept { return _s < listing->Filename(_i); }
    };

    const auto begin = m_EntriesByRawName.begin();
    const auto end = m_EntriesByRawName.end();

    // O( 2 * logN )
    const auto [first, last] = std::equal_range(begin, end, _filename, Cmp{m_Listing.get()});

    return {m_EntriesByRawName.data() + std::distance(begin, first),
            m_EntriesByRawName.data() + std::distance(begin, last)};
}

std::string Model::DirectoryPathWithoutTrailingSlash() const
{
    if( !m_Listing->HasCommonDirectory() )
        return "";

    std::string path = m_Listing->Directory(0);
    if( path.size() > 1 )
        path.pop_back();

    return path;
}

std::string Model::DirectoryPathWithTrailingSlash() const
{
    if( !m_Listing->HasCommonDirectory() )
        return "";
    return m_Listing->Directory();
}

std::string Model::DirectoryPathShort() const
{
    const std::string tmp = DirectoryPathWithoutTrailingSlash();
    const auto i = tmp.rfind('/');
    if( i != std::string::npos )
        return tmp.c_str() + i + 1;
    return "";
}

std::string Model::VerboseDirectoryFullPath() const
{
    if( !m_Listing || !m_Listing->IsUniform() )
        return "";
    std::array<VFSHost *, 32> hosts;
    int hosts_n = 0;

    VFSHost *cur = m_Listing->Host().get();
    while( cur ) {
        hosts[hosts_n++] = cur;
        cur = cur->Parent().get();
    }

    std::string s;
    while( hosts_n > 0 )
        s += hosts[--hosts_n]->Configuration().VerboseJunction();
    s += m_Listing->Directory();
    if( s.back() != '/' )
        s += '/';
    return s;
}

static void DoRawSort(const VFSListing &_from, std::vector<unsigned> &_to)
{
    _to.resize(_from.Count());
    std::ranges::iota(_to, 0);
    SortListingEntriesByRawName(_to, _from, _to.size() >= g_ParallelSortThresh);
}

void Model::SetSortMode(struct SortMode _mode)
{
    if( m_CustomSortMode == _mode )
        return;

    const bool was_no_sort = (m_CustomSortMode.sort == SortMode::SortNoSort);
    m_CustomSortMode = _mode;
    if( m_CustomSortMode.sort == SortMode::SortNoSort ) {
        if( !was_no_sort && m_EntriesByCustomSort.size() > 1 ) {
            if( m_EntriesByCustomSort.size() >= g_ParallelSortThresh )
                pstld::sort(m_EntriesByCustomSort.begin(), m_EntriesByCustomSort.end());
            else
                std::ranges::sort(m_EntriesByCustomSort);
        }
        m_ReverseToCustomSort.clear();
    }
    else {
        SortCustomEntries();
    }
    BuildSoftFilteringIndeces();
}

// need to call UpdateStatictics() after this method since we alter selected set
void Model::ClearSelectedFlagsFromHiddenElements()
{
    bool changed = false;
    for( auto &vd : m_VolatileData ) {
        if( !vd.is_shown() && vd.is_selected() ) {
            vd.toggle_selected(false);
            changed = true;
        }
    }
    if( changed )
        ++m_SelectionMutationCounter;
}

SortMode Model::SortMode() const
{
    return m_CustomSortMode;
}

void Model::RecomputeRawListingStats()
{
    m_CachedRawRegFilesAmount = 0;
    m_CachedBytesInRawRegFiles = 0;
    if( m_Listing.get() == nullptr )
        return;
    const auto &listing = *m_Listing;
    for( unsigned i = 0, e = listing.Count(); i != e; ++i ) {
        if( listing.IsReg(i) ) {
            m_CachedBytesInRawRegFiles += static_cast<int64_t>(listing.Size(i));
            m_CachedRawRegFilesAmount++;
        }
    }
}

void Model::UpdateStatictics()
{
    m_Stats = Statistics{};
    if( m_Listing.get() == nullptr )
        return;
    assert(m_Listing->Count() == m_VolatileData.size());

    m_Stats.total_entries_amount = m_Listing->Count();
    if( !m_Listing->Empty() && m_Listing->IsDotDot(0) )
        m_Stats.total_entries_amount--;

    m_Stats.raw_reg_files_amount = m_CachedRawRegFilesAmount;
    m_Stats.bytes_in_raw_reg_files = m_CachedBytesInRawRegFiles;

    // calculate totals for selected. look only for entries which is visible (sorted/filtered ones)
    for( const auto n : m_EntriesByCustomSort ) {
        const auto &vd = m_VolatileData[n];
        if( vd.is_selected() ) {
            m_Stats.bytes_in_selected_entries += vd.is_size_calculated() ? vd.size : 0;

            m_Stats.selected_entries_amount++;
            if( m_Listing->IsDir(n) )
                m_Stats.selected_dirs_amount++;
            else
                m_Stats.selected_reg_amount++;
        }
    }
}

int Model::SortedIndexForRawIndex(int _index) const noexcept
{
    if( _index < 0 || static_cast<size_t>(_index) >= m_ReverseToCustomSort.size() )
        return -1;

    const unsigned reverse = m_ReverseToCustomSort[_index];
    if( reverse == std::numeric_limits<unsigned>::max() )
        return -1;
    else
        return static_cast<int>(reverse);
}

int Model::RawIndexForSortIndex(int _index) const noexcept
{
    if( _index < 0 || _index >= static_cast<int>(m_EntriesByCustomSort.size()) )
        return -1;
    return m_EntriesByCustomSort[_index];
}

VFSListingItem Model::EntryAtRawPosition(int _pos) const noexcept
{
    if( _pos >= 0 && _pos < static_cast<int>(m_Listing->Count()) )
        return m_Listing->Item(_pos);
    return {};
}

bool Model::IsValidSortPosition(int _pos) const noexcept
{
    return RawIndexForSortIndex(_pos) >= 0;
}

VFSListingItem Model::EntryAtSortPosition(int _pos) const noexcept
{
    return EntryAtRawPosition(RawIndexForSortIndex(_pos));
}

int Model::SortPositionOfEntry(const VFSListingItem &_item) const noexcept
{
    if( _item.Listing() != m_Listing ) {
        Log::Warn("Model::SortPositionOfEntry has been provided with an unrelated vfs item");
        return -1;
    }
    return SortedIndexForRawIndex(_item.Index());
}

void Model::CustomFlagsSelectRaw(int _at_raw_pos, bool _is_selected)
{
    if( _at_raw_pos < 0 || _at_raw_pos >= static_cast<int>(m_Listing->Count()) )
        return;

    if( m_Listing->IsDotDot(_at_raw_pos) )
        return; // assuming we can't select dotdot entry

    auto &vd = m_VolatileData[_at_raw_pos];

    if( vd.is_selected() == _is_selected ) // check if item is already selected
        return;

    const auto sz = vd.is_size_calculated() ? vd.size : 0;
    if( _is_selected ) {
        m_Stats.bytes_in_selected_entries += sz;
        m_Stats.selected_entries_amount++;
        if( m_Listing->IsDir(_at_raw_pos) )
            m_Stats.selected_dirs_amount++;
        else
            m_Stats.selected_reg_amount++; // mb another check for reg here?
    }
    else {
        m_Stats.bytes_in_selected_entries =
            m_Stats.bytes_in_selected_entries >= static_cast<int64_t>(sz) ? m_Stats.bytes_in_selected_entries - sz : 0;

        assert(m_Stats.selected_entries_amount > 0); // sanity check
        m_Stats.selected_entries_amount--;
        if( m_Listing->IsDir(_at_raw_pos) ) {
            assert(m_Stats.selected_dirs_amount > 0);
            m_Stats.selected_dirs_amount--;
        }
        else {
            assert(m_Stats.selected_reg_amount > 0);
            m_Stats.selected_reg_amount--;
        }
    }
    vd.toggle_selected(_is_selected);
    ++m_SelectionMutationCounter;
}

void Model::CustomFlagsSelectSorted(int _at_sorted_pos, bool _is_selected)
{
    if( _at_sorted_pos < 0 || _at_sorted_pos >= static_cast<int>(m_EntriesByCustomSort.size()) )
        return;

    CustomFlagsSelectRaw(m_EntriesByCustomSort[_at_sorted_pos], _is_selected);
}

bool Model::CustomFlagsSelectSorted(const std::vector<bool> &_is_selected)
{
    const auto &listing = *m_Listing;
    const size_t n = std::min(_is_selected.size(), m_EntriesByCustomSort.size());
    bool changed = false;
    int64_t bytes_delta = 0;
    int32_t entries_delta = 0;
    int32_t dirs_delta = 0;
    int32_t reg_delta = 0;

    for( size_t i = 0; i != n; ++i ) {
        const unsigned raw_pos = m_EntriesByCustomSort[i];
        if( listing.IsDotDot(raw_pos) )
            continue;
        auto &vd = m_VolatileData[raw_pos];
        const bool old_sel = vd.is_selected();
        const bool new_sel = _is_selected[i];
        if( old_sel == new_sel )
            continue;

        changed = true;
        vd.toggle_selected(new_sel);
        const int64_t sz = vd.is_size_calculated() ? static_cast<int64_t>(vd.size) : 0;
        if( new_sel ) {
            bytes_delta += sz;
            ++entries_delta;
            if( listing.IsDir(raw_pos) )
                ++dirs_delta;
            else
                ++reg_delta;
        }
        else {
            bytes_delta -= sz;
            --entries_delta;
            if( listing.IsDir(raw_pos) )
                --dirs_delta;
            else
                --reg_delta;
        }
    }
    if( changed ) {
        m_Stats.bytes_in_selected_entries = std::max<int64_t>(0, m_Stats.bytes_in_selected_entries + bytes_delta);
        m_Stats.selected_entries_amount += entries_delta;
        m_Stats.selected_dirs_amount += dirs_delta;
        m_Stats.selected_reg_amount += reg_delta;
        assert(m_Stats.selected_entries_amount >= 0);
        assert(m_Stats.selected_dirs_amount >= 0);
        assert(m_Stats.selected_reg_amount >= 0);
        ++m_SelectionMutationCounter;
    }
    return changed;
}

std::vector<std::string> Model::SelectedEntriesFilenames() const
{
    std::vector<std::string> list;
    for( int i = 0, e = static_cast<int>(m_VolatileData.size()); i != e; ++i )
        if( m_VolatileData[i].is_selected() )
            list.emplace_back(m_Listing->Filename(i));
    return list;
}

std::vector<VFSListingItem> Model::SelectedEntriesUnsorted() const
{
    std::vector<VFSListingItem> list;
    for( int i = 0, e = static_cast<int>(m_VolatileData.size()); i != e; ++i )
        if( m_VolatileData[i].is_selected() )
            list.emplace_back(m_Listing->Item(i));
    return list;
}

std::vector<VFSListingItem> Model::SelectedEntriesSorted() const
{
    std::vector<VFSListingItem> list;
    const auto sorted_count = SortedEntriesCount();
    for( int i = 0; i < sorted_count; ++i ) {
        assert(i < static_cast<int>(m_EntriesByCustomSort.size()));
        const auto raw_index = m_EntriesByCustomSort[i];
        assert(raw_index < m_VolatileData.size());
        if( m_VolatileData[raw_index].is_selected() )
            list.emplace_back(m_Listing->Item(raw_index));
    }
    return list;
}

bool Model::SetCalculatedSizeForDirectory(std::string_view _filename, std::string_view _directory, uint64_t _size)
{
    if( _filename.empty() || _directory.empty() || _size == ItemVolatileData::invalid_size )
        return false;

    // O(logN) - binary search over all elements
    const auto raw_indices = RawIndicesForName(_filename);

    // O(N) over the items with the same filename, usually N=1
    for( const auto raw_index : raw_indices ) {
        assert(m_Listing->Filename(raw_index) == _filename);
        if( m_Listing->IsDir(raw_index) && m_Listing->Directory(raw_index) == _directory ) {
            auto &vd = m_VolatileData[raw_index];
            if( vd.size == _size )
                return true;

            int64_t selected_delta = 0;
            if( vd.is_selected() && vd.is_shown() ) {
                const uint64_t old_sz = vd.is_size_calculated() ? vd.size : 0;
                selected_delta = static_cast<int64_t>(_size) - static_cast<int64_t>(old_sz);
            }
            vd.size = _size;

            FinalizeSettingCalculatedSizes(selected_delta);
            return true;
        }
    }

    return false;
}

size_t Model::SetCalculatedSizesForDirectories(std::span<const std::string_view> _filenames,
                                               std::span<const std::string_view> _directories,
                                               std::span<const uint64_t> _sizes)
{
    if( _filenames.size() != _directories.size() || _filenames.size() != _sizes.size() )
        return 0;

    size_t num_set = 0;
    size_t num_changed = 0;
    int64_t selected_delta = 0;
    const auto listing = m_Listing.get();

    // O(N) iterate over the entire input set
    for( size_t ind = 0; ind != _filenames.size(); ++ind ) {
        const auto filename = _filenames[ind];
        const auto directory = _directories[ind];
        const auto size = _sizes[ind];

        // O(logN) - binary search over all elements in the listing
        const auto raw_indices = RawIndicesForName(filename);

        // O(N) over the items with the same filename, usually N=1
        for( const auto raw_index : raw_indices ) {
            assert(listing->Filename(raw_index) == filename);
            if( listing->IsDir(raw_index) && listing->Directory(raw_index) == directory ) {
                ++num_set;
                auto &vd = m_VolatileData[raw_index];
                if( vd.size != size ) {
                    if( vd.is_selected() && vd.is_shown() ) {
                        const uint64_t old_sz = vd.is_size_calculated() ? vd.size : 0;
                        const uint64_t new_sz = (size != ItemVolatileData::invalid_size) ? size : 0;
                        selected_delta += static_cast<int64_t>(new_sz) - static_cast<int64_t>(old_sz);
                    }
                    vd.size = size;
                    ++num_changed;
                }
                break;
            }
        }
    }

    if( num_changed != 0 )
        FinalizeSettingCalculatedSizes(selected_delta);

    return num_set;
}

size_t Model::SetCalculatedSizesForDirectories(std::span<const unsigned> _raw_items_indices,
                                               std::span<const uint64_t> _sizes)
{
    if( _raw_items_indices.size() != _sizes.size() )
        return 0;

    size_t num_set = 0;
    size_t num_changed = 0;
    int64_t selected_delta = 0;
    const auto listing = m_Listing.get();
    const auto items_count = listing->Count();

    // O(N) iterate over the entire input set
    for( size_t ind = 0; ind != _raw_items_indices.size(); ++ind ) {
        const unsigned raw_index = _raw_items_indices[ind];
        const uint64_t size = _sizes[ind];
        if( raw_index >= items_count )
            throw std::out_of_range("SetCalculatedSizesForDirectories: invalid index");

        if( listing->IsDir(raw_index) ) {
            ++num_set;
            auto &vd = m_VolatileData[raw_index];
            if( vd.size != size ) {
                if( vd.is_selected() && vd.is_shown() ) {
                    const uint64_t old_sz = vd.is_size_calculated() ? vd.size : 0;
                    const uint64_t new_sz = (size != ItemVolatileData::invalid_size) ? size : 0;
                    selected_delta += static_cast<int64_t>(new_sz) - static_cast<int64_t>(old_sz);
                }
                vd.size = size;
                ++num_changed;
            }
        }
    }

    if( num_changed != 0 )
        FinalizeSettingCalculatedSizes(selected_delta);

    return num_set;
}

void Model::FinalizeSettingCalculatedSizes(int64_t _selected_size_delta)
{
    ++m_CalculatedSizesGeneration;
    if( _selected_size_delta != 0 ) {
        m_Stats.bytes_in_selected_entries =
            std::max<int64_t>(0, m_Stats.bytes_in_selected_entries + _selected_size_delta);
    }
    if( m_CustomSortMode.sort == SortMode::SortBySize || m_CustomSortMode.sort == SortMode::SortBySizeRev ) {
        SortCustomEntries();
        BuildSoftFilteringIndeces();
    }
}

void Model::CustomIconClearAll()
{
    for( auto &vd : m_VolatileData )
        vd.icon = 0;
}

void Model::CustomFlagsClearHighlights()
{
    for( auto &vd : m_VolatileData )
        vd.toggle_highlight(false);
}

int Model::SortedIndexForName(std::string_view _filename) const noexcept
{
    return SortedIndexForRawIndex(RawIndexForName(_filename));
}

bool Model::ClearTextFiltering()
{
    if( m_SoftFiltering.text == nil && m_HardFiltering.text.text == nil )
        return false;

    const bool had_hard_text = m_HardFiltering.text.text != nil;
    m_SoftFiltering.text = nil;
    m_HardFiltering.text.text = nil;

    ResetHighlights();

    if( had_hard_text ) {
        DoSortWithHardFiltering();
        ClearSelectedFlagsFromHiddenElements(); // not sure if this is needed here
        BuildSoftFilteringIndeces();
        UpdateStatictics();
    }
    else {
        m_EntriesBySoftFiltering.clear();
        m_EntriesBySoftFiltering.shrink_to_fit();
    }
    return true;
}

void Model::SetHardFiltering(const HardFilter &_filter)
{
    if( m_HardFiltering == _filter )
        return;

    m_HardFiltering = _filter;

    DoSortWithHardFiltering();
    ClearSelectedFlagsFromHiddenElements();
    BuildSoftFilteringIndeces();
    UpdateStatictics();
}

HardFilter Model::HardFiltering() const
{
    return m_HardFiltering;
}

void Model::SortCustomEntries()
{
    m_ReverseToCustomSort.clear();

    const unsigned size = m_Listing->Count();
    if( size == 0 || m_EntriesByCustomSort.empty() || m_CustomSortMode.sort == SortMode::SortNoSort )
        return;

    const size_t dotdot_prefix = m_Listing->IsDotDot(m_EntriesByCustomSort.front()) ? 1 : 0;
    const std::span<unsigned> to_sort{m_EntriesByCustomSort.data() + dotdot_prefix,
                                      m_EntriesByCustomSort.size() - dotdot_prefix};
    SortListingEntries(to_sort, *m_Listing, m_VolatileData, m_CustomSortMode, to_sort.size() >= g_ParallelSortThresh);

    m_ReverseToCustomSort.resize(size);
    std::ranges::fill(m_ReverseToCustomSort, std::numeric_limits<unsigned>::max());
    for( unsigned i = 0, e = static_cast<unsigned>(m_EntriesByCustomSort.size()); i != e; ++i ) {
        const unsigned forward_index = m_EntriesByCustomSort[i];
        assert(forward_index < size);
        m_ReverseToCustomSort[forward_index] = i;
    }
}

void Model::DoSortWithHardFiltering()
{
    m_EntriesByCustomSort.clear();
    m_ReverseToCustomSort.clear();

    const unsigned size = m_Listing->Count();

    if( size == 0 )
        return;

    m_EntriesByCustomSort.reserve(size);
    ResetHighlights();
    for( auto &vd : m_VolatileData )
        vd.toggle_shown(true);

    if( m_HardFiltering.IsFiltering() ) {
        const bool hightlight_results = m_HardFiltering.text.hightlight_results && m_HardFiltering.text.IsFiltering();
        const PreparedTextualFilter prepared_text{m_HardFiltering.text};
        const bool show_hidden = m_HardFiltering.show_hidden;

        if( size >= g_ParallelSortThresh ) {
            struct MatchResult {
                QuickSearchHighlight highlight;
                uint8_t matched = 0;
            };
            std::vector<MatchResult> results(size);
            const size_t num_chunks = (size + g_FilterChunkSize - 1) / g_FilterChunkSize;
            const VFSListing *const listing_ptr = m_Listing.get();
            const PreparedTextualFilter *const prepared_ptr = &prepared_text;
            MatchResult *const results_ptr = results.data();
            dispatch_apply(
                num_chunks, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^(size_t _chunk_idx) {
                  @autoreleasepool {
                      const unsigned begin = static_cast<unsigned>(_chunk_idx * g_FilterChunkSize);
                      const unsigned end = static_cast<unsigned>(std::min<size_t>(size, begin + g_FilterChunkSize));
                      for( unsigned i = begin; i != end; ++i ) {
                          if( !show_hidden && listing_ptr->IsHidden(i) )
                              continue;
                          QuickSearchHighlight hl;
                          if( prepared_ptr->IsValidListingItem(*listing_ptr, i, hl) ) {
                              results_ptr[i].highlight = hl;
                              results_ptr[i].matched = 1;
                          }
                      }
                  }
                });
            for( unsigned i = 0; i != size; ++i ) {
                if( results[i].matched == 0 ) {
                    m_VolatileData[i].toggle_shown(false);
                }
                else {
                    if( hightlight_results && !results[i].highlight.empty() )
                        SetHighlightForRawIndex(i, results[i].highlight);
                    m_EntriesByCustomSort.push_back(i);
                }
            }
        }
        else {
            const VFSListing &listing = *m_Listing;
            for( unsigned i = 0; i != size; ++i ) {
                if( !show_hidden && listing.IsHidden(i) ) {
                    m_VolatileData[i].toggle_shown(false);
                    continue;
                }
                QuickSearchHighlight found_range;
                if( !prepared_text.IsValidListingItem(listing, i, found_range) ) {
                    m_VolatileData[i].toggle_shown(false);
                }
                else {
                    if( hightlight_results && !found_range.empty() )
                        SetHighlightForRawIndex(i, found_range);
                    m_EntriesByCustomSort.push_back(i);
                }
            }
        }
    }
    else {
        m_EntriesByCustomSort.resize(m_Listing->Count());
        std::ranges::iota(m_EntriesByCustomSort, 0);
    }

    SortCustomEntries();
}

void Model::SetSoftFiltering(const TextualFilter &_filter)
{
    m_SoftFiltering = _filter;
    BuildSoftFilteringIndeces();
}

TextualFilter Model::SoftFiltering() const
{
    return m_SoftFiltering;
}

const std::vector<unsigned> &Model::EntriesBySoftFiltering() const noexcept
{
    return m_EntriesBySoftFiltering;
}

static void BuildSoftFilteringData(const VFSListing &_listing,
                                   std::span<const unsigned> _entries_by_custom_sort,
                                   const TextualFilter &_soft_filtering,
                                   const bool _has_hard_text_filtering,
                                   std::vector<unsigned> &_out_soft,
                                   std::vector<QuickSearchHighlight> &_out_highlights)
{
    if( _soft_filtering.IsFiltering() ) {
        _out_soft.clear();
        const size_t n = _entries_by_custom_sort.size();
        _out_soft.reserve(std::min<size_t>(n, 4096));
        if( _soft_filtering.hightlight_results || !_has_hard_text_filtering ) {
            _out_highlights.clear();
            _out_highlights.shrink_to_fit();
        }

        const PreparedTextualFilter prepared_text{_soft_filtering};
        const unsigned listing_count = _listing.Count();
        const auto set_highlight = [&](unsigned _raw_index, const QuickSearchHighlight &_hl) {
            if( _raw_index >= listing_count )
                return;
            if( _hl.empty() && _out_highlights.empty() )
                return;
            if( _out_highlights.size() != listing_count )
                _out_highlights.resize(listing_count);
            _out_highlights[_raw_index] = _hl;
        };

        if( n >= g_ParallelSortThresh ) {
            struct MatchResult {
                QuickSearchHighlight highlight;
                uint8_t matched = 0;
            };
            std::vector<MatchResult> results(n);
            const size_t num_chunks = (n + g_FilterChunkSize - 1) / g_FilterChunkSize;
            const VFSListing *const listing_ptr = &_listing;
            const unsigned *const sorted_ptr = _entries_by_custom_sort.data();
            const PreparedTextualFilter *const prepared_ptr = &prepared_text;
            MatchResult *const results_ptr = results.data();
            dispatch_apply(
                num_chunks, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^(size_t _chunk_idx) {
                  @autoreleasepool {
                      const size_t begin = _chunk_idx * g_FilterChunkSize;
                      const size_t end = std::min(n, begin + g_FilterChunkSize);
                      for( size_t i = begin; i != end; ++i ) {
                          QuickSearchHighlight hl;
                          if( prepared_ptr->IsValidListingItem(*listing_ptr, sorted_ptr[i], hl) ) {
                              results_ptr[i].highlight = hl;
                              results_ptr[i].matched = 1;
                          }
                      }
                  }
                });
            for( size_t i = 0; i != n; ++i ) {
                if( results[i].matched == 0 )
                    continue;
                _out_soft.push_back(static_cast<unsigned>(i));
                if( _soft_filtering.hightlight_results && !results[i].highlight.empty() )
                    set_highlight(_entries_by_custom_sort[i], results[i].highlight);
            }
        }
        else {
            for( size_t i = 0; i != n; ++i ) {
                QuickSearchHighlight found_range;
                const unsigned raw_index = _entries_by_custom_sort[i];
                if( prepared_text.IsValidListingItem(_listing, raw_index, found_range) ) {
                    _out_soft.push_back(static_cast<unsigned>(i));
                    if( _soft_filtering.hightlight_results && !found_range.empty() )
                        set_highlight(raw_index, found_range);
                }
            }
        }
    }
    else {
        if( !_has_hard_text_filtering ) {
            _out_highlights.clear();
            _out_highlights.shrink_to_fit();
        }
        // An empty array means "identity": every sorted entry is visible in its own position.
        // Not materialising the whole iota saves 4MB on a million-entry listing.
        _out_soft.clear();
        _out_soft.shrink_to_fit();
    }
}

void Model::BuildSoftFilteringIndeces()
{
    BuildSoftFilteringData(*m_Listing,
                           m_EntriesByCustomSort,
                           m_SoftFiltering,
                           m_HardFiltering.text.IsFiltering() && m_HardFiltering.text.hightlight_results,
                           m_EntriesBySoftFiltering,
                           m_Highlights);
}

QuickSearchHighlight Model::HighlightForRawIndex(unsigned _raw_index) const noexcept
{
    if( _raw_index >= m_Highlights.size() )
        return {};
    return m_Highlights[_raw_index];
}

QuickSearchHighlight Model::HighlightForSortPosition(int _sort_pos) const noexcept
{
    if( _sort_pos < 0 || static_cast<size_t>(_sort_pos) >= m_EntriesByCustomSort.size() )
        return {};
    return HighlightForRawIndex(m_EntriesByCustomSort[_sort_pos]);
}

static void InitAppendedVolatileData(ItemVolatileData &_vd, const VFSListing &_listing, unsigned _index)
{
    _vd = ItemVolatileData{};
    if( _listing.IsDir(_index) ) {
        if( _listing.HasSize(_index) ) {
            const auto sz = _listing.Size(_index);
            if( sz != std::numeric_limits<uint64_t>::max() )
                _vd.size = sz;
        }
    }
    else if( _listing.HasSize(_index) ) {
        _vd.size = _listing.Size(_index);
    }
}

static void MergeAppendedIndices(const VFSListing &_listing,
                                 const unsigned _old_count,
                                 const unsigned _appended_count,
                                 std::span<ItemVolatileData> _vd,
                                 const SortMode _sort_mode,
                                 const HardFilter &_hard_filtering,
                                 std::vector<unsigned> &_entries_by_raw_name,
                                 std::vector<unsigned> &_entries_by_custom_sort,
                                 std::vector<unsigned> &_reverse_to_custom_sort,
                                 std::vector<QuickSearchHighlight> *_out_highlights)
{
    const unsigned new_count = _old_count + _appended_count;
    constexpr unsigned invalid = std::numeric_limits<unsigned>::max();

    const auto merge_raw_name = [&] {
        const auto name_less = [&](unsigned _lhs, unsigned _rhs) {
            return _listing.Filename(_lhs) < _listing.Filename(_rhs);
        };
        std::vector<unsigned> appended_by_name;
        appended_by_name.reserve(_appended_count);
        for( unsigned i = _old_count; i != new_count; ++i )
            appended_by_name.emplace_back(i);
        SortListingEntriesByRawName(appended_by_name, _listing, appended_by_name.size() >= g_ParallelSortThresh);
        if( _entries_by_raw_name.size() == _old_count ) {
            _entries_by_raw_name.insert(_entries_by_raw_name.end(), appended_by_name.begin(), appended_by_name.end());
            std::ranges::inplace_merge(_entries_by_raw_name.begin(),
                                       _entries_by_raw_name.begin() + _old_count,
                                       _entries_by_raw_name.end(),
                                       name_less);
        }
        else {
            // The model is unexpectedly out of sync - rebuild the order instead of merging into a
            // range whose bounds do not make sense.
            _entries_by_raw_name.resize(new_count);
            std::ranges::iota(_entries_by_raw_name, 0u);
            SortListingEntriesByRawName(
                _entries_by_raw_name, _listing, _entries_by_raw_name.size() >= g_ParallelSortThresh);
        }
    };

    const auto merge_custom_and_reverse = [&] {
        const bool show_hidden = _hard_filtering.show_hidden;
        const bool has_hard_text = _hard_filtering.text.IsFiltering();
        const bool collect_hard_highlights =
            _out_highlights != nullptr && has_hard_text && _hard_filtering.text.hightlight_results;
        if( collect_hard_highlights && !_out_highlights->empty() && _out_highlights->size() < new_count )
            _out_highlights->resize(new_count);
        const PreparedTextualFilter prepared_hard{_hard_filtering.text};
        const auto visible = [&](unsigned _i) {
            if( !show_hidden && _listing.IsHidden(_i) )
                return false;
            if( !has_hard_text )
                return true;
            QuickSearchHighlight hl;
            if( !prepared_hard.IsValidListingItem(_listing, _i, hl) )
                return false;
            if( collect_hard_highlights && !hl.empty() ) {
                if( _out_highlights->size() != new_count )
                    _out_highlights->resize(new_count);
                (*_out_highlights)[_i] = hl;
            }
            return true;
        };
        // dot-dot is pinned to the top and is not part of the merge; it may also be filtered out,
        // so the actual array decides rather than the listing.
        const size_t dotdot_prefix =
            (!_entries_by_custom_sort.empty() && _listing.IsDotDot(_entries_by_custom_sort.front())) ? 1 : 0;
        const size_t old_visible = _entries_by_custom_sort.size();
        if( _sort_mode.sort != SortMode::SortNoSort ) {
            std::vector<unsigned> appended_sorted;
            appended_sorted.reserve(_appended_count);
            for( unsigned i = _old_count; i != new_count; ++i ) {
                const bool vis = visible(i);
                _vd[i].toggle_shown(vis);
                if( vis )
                    appended_sorted.emplace_back(i);
            }
            SortListingEntries(
                appended_sorted, _listing, _vd, _sort_mode, appended_sorted.size() >= g_ParallelSortThresh);
            if( !appended_sorted.empty() ) {
                const IndirectListingComparator cmp{_listing, _vd, _sort_mode};
                const auto appended_less = [&](unsigned _lhs, unsigned _rhs) { return cmp(_lhs, _rhs); };
                _entries_by_custom_sort.insert(
                    _entries_by_custom_sort.end(), appended_sorted.begin(), appended_sorted.end());
                std::ranges::inplace_merge(_entries_by_custom_sort.begin() + dotdot_prefix,
                                           _entries_by_custom_sort.begin() + old_visible,
                                           _entries_by_custom_sort.end(),
                                           appended_less);
            }
        }
        else {
            for( unsigned i = _old_count; i != new_count; ++i ) {
                const bool vis = visible(i);
                _vd[i].toggle_shown(vis);
                if( vis )
                    _entries_by_custom_sort.emplace_back(i);
            }
        }

        _reverse_to_custom_sort.resize(new_count);
        std::ranges::fill(_reverse_to_custom_sort, invalid);
        for( unsigned i = 0, e = static_cast<unsigned>(_entries_by_custom_sort.size()); i != e; ++i ) {
            const unsigned raw_index = _entries_by_custom_sort[i];
            assert(raw_index < new_count);
            _reverse_to_custom_sort[raw_index] = i;
        }
    };

    if( new_count >= g_ParallelSortThresh ) {
        const base::DispatchGroup exec_group{base::DispatchGroup::High};
        exec_group.Run(merge_raw_name);
        exec_group.Run(merge_custom_and_reverse);
        exec_group.Wait();
    }
    else {
        merge_raw_name();
        merge_custom_and_reverse();
    }
}

void Model::ApplyAppendedListing(const VFSListingPtr &_listing, const unsigned _appended_count)
{
    assert(dispatch_is_main_queue());
    assert(_listing);
    assert(_listing->IsUniform());
    assert(m_Listing && m_Listing->IsUniform());

    const unsigned old_count = m_Listing->Count();
    const unsigned new_count = _listing->Count();
    if( new_count != old_count + _appended_count )
        throw std::logic_error("Model::ApplyAppendedListing: listing doesn't match the patch");

    // The retained entries keep their raw indices, so the volatile data only grows.
    m_VolatileData.resize(new_count);
    for( unsigned i = old_count; i != new_count; ++i )
        InitAppendedVolatileData(m_VolatileData[i], *_listing, i);

    const bool preserve_hard_highlights = m_HardFiltering.text.IsFiltering() &&
                                          m_HardFiltering.text.hightlight_results &&
                                          !(m_SoftFiltering.IsFiltering() && m_SoftFiltering.hightlight_results);

    MergeAppendedIndices(*_listing,
                         old_count,
                         _appended_count,
                         m_VolatileData,
                         m_CustomSortMode,
                         m_HardFiltering,
                         m_EntriesByRawName,
                         m_EntriesByCustomSort,
                         m_ReverseToCustomSort,
                         preserve_hard_highlights ? &m_Highlights : nullptr);

    m_Listing = _listing;

    BuildSoftFilteringIndeces();

    // Statistics: only the totals change, the selection is untouched by an append.
    m_Stats.total_entries_amount = m_Listing->Count();
    if( !m_Listing->Empty() && m_Listing->IsDotDot(0) )
        m_Stats.total_entries_amount--;
    for( unsigned i = old_count; i != new_count; ++i )
        if( m_Listing->IsReg(i) ) {
            m_Stats.bytes_in_raw_reg_files += m_Listing->Size(i);
            m_Stats.raw_reg_files_amount++;
        }
    m_CachedRawRegFilesAmount = m_Stats.raw_reg_files_amount;
    m_CachedBytesInRawRegFiles = m_Stats.bytes_in_raw_reg_files;
}

Model::AppendState Model::MakeAppendState(const PreparedLoad &_prepared, struct SortMode _sort_mode)
{
    AppendState state;
    state.listing = _prepared.listing;
    state.type = _prepared.type;
    state.sort_mode = _sort_mode;
    state.hard_filtering = _prepared.hard_filtering;
    state.soft_filtering = _prepared.soft_filtering;
    state.volatile_data = _prepared.volatile_data;
    state.entries_by_raw_name = _prepared.entries_by_raw_name;
    state.entries_by_custom_sort = _prepared.entries_by_custom_sort;
    state.highlights = _prepared.highlights;
    return state;
}

Model::PreparedAppend
Model::PrepareAppend(const VFSListingPtr &_listing, const unsigned _appended_count, AppendState &_state)
{
    if( !_listing || !_state.listing )
        throw std::logic_error("Model::PrepareAppend: listing can't be nullptr");
    const unsigned old_count = _state.listing->Count();
    const unsigned new_count = _listing->Count();
    if( new_count != old_count + _appended_count )
        throw std::logic_error("Model::PrepareAppend: listing doesn't match the patch");

    PreparedAppend prepared;
    prepared.base_listing = _state.listing;
    prepared.listing = _listing;
    prepared.appended_count = _appended_count;
    prepared.type = _state.type;
    prepared.sort_mode = _state.sort_mode;
    prepared.hard_filtering = _state.hard_filtering;
    prepared.soft_filtering = _state.soft_filtering;

    _state.volatile_data.resize(new_count);
    for( unsigned i = old_count; i != new_count; ++i )
        InitAppendedVolatileData(_state.volatile_data[i], *_listing, i);

    const bool preserve_hard_highlights =
        _state.hard_filtering.text.IsFiltering() && _state.hard_filtering.text.hightlight_results &&
        !(_state.soft_filtering.IsFiltering() && _state.soft_filtering.hightlight_results);

    MergeAppendedIndices(*_listing,
                         old_count,
                         _appended_count,
                         _state.volatile_data,
                         _state.sort_mode,
                         _state.hard_filtering,
                         _state.entries_by_raw_name,
                         _state.entries_by_custom_sort,
                         prepared.reverse_to_custom_sort,
                         preserve_hard_highlights ? &_state.highlights : nullptr);

    // Copy appended_volatile_data AFTER MergeAppendedIndices sets toggle_shown() on each new entry.
    prepared.appended_volatile_data.assign(_state.volatile_data.begin() + old_count, _state.volatile_data.end());

    _state.listing = _listing;
    prepared.entries_by_raw_name = _state.entries_by_raw_name;
    prepared.entries_by_custom_sort = _state.entries_by_custom_sort;
    if( preserve_hard_highlights )
        prepared.highlights = _state.highlights;

    BuildSoftFilteringData(*_listing,
                           _state.entries_by_custom_sort,
                           _state.soft_filtering,
                           _state.hard_filtering.text.IsFiltering() && _state.hard_filtering.text.hightlight_results,
                           prepared.entries_by_soft_filtering,
                           prepared.highlights);

    for( unsigned i = old_count; i != new_count; ++i ) {
        if( _listing->IsReg(i) ) {
            prepared.added_reg_bytes += _listing->Size(i);
            ++prepared.added_reg_files;
        }
    }
    return prepared;
}

bool Model::TryInstallPreparedAppend(PreparedAppend &&_prepared)
{
    assert(dispatch_is_main_queue());
    if( !_prepared.listing || m_Listing != _prepared.base_listing || m_Type != _prepared.type ||
        m_CustomSortMode != _prepared.sort_mode || m_HardFiltering != _prepared.hard_filtering ||
        m_SoftFiltering != _prepared.soft_filtering )
        return false;
    if( (m_CustomSortMode.sort == SortMode::SortBySize || m_CustomSortMode.sort == SortMode::SortBySizeRev) &&
        m_CalculatedSizesGeneration != 0 )
        return false;

    const unsigned old_count = m_Listing->Count();
    const unsigned new_count = _prepared.listing->Count();
    if( new_count != old_count + _prepared.appended_count || m_VolatileData.size() != old_count ||
        _prepared.appended_volatile_data.size() != _prepared.appended_count )
        return false;

    m_VolatileData.insert(
        m_VolatileData.end(), _prepared.appended_volatile_data.begin(), _prepared.appended_volatile_data.end());
    m_EntriesByRawName = std::move(_prepared.entries_by_raw_name);
    m_EntriesByCustomSort = std::move(_prepared.entries_by_custom_sort);
    m_ReverseToCustomSort = std::move(_prepared.reverse_to_custom_sort);
    m_EntriesBySoftFiltering = std::move(_prepared.entries_by_soft_filtering);
    m_Highlights = std::move(_prepared.highlights);
    m_Listing = std::move(_prepared.listing);

    m_Stats.total_entries_amount = static_cast<int>(m_Listing->Count());
    if( !m_Listing->Empty() && m_Listing->IsDotDot(0) )
        m_Stats.total_entries_amount--;
    m_Stats.bytes_in_raw_reg_files += _prepared.added_reg_bytes;
    m_Stats.raw_reg_files_amount += _prepared.added_reg_files;
    m_CachedRawRegFilesAmount = m_Stats.raw_reg_files_amount;
    m_CachedBytesInRawRegFiles = m_Stats.bytes_in_raw_reg_files;
    return true;
}

void Model::SetHighlightForRawIndex(unsigned _raw_index, const QuickSearchHighlight &_highlight)
{
    if( _raw_index >= m_Listing->Count() )
        return;
    if( _highlight.empty() && m_Highlights.empty() )
        return;
    if( m_Highlights.size() != m_Listing->Count() )
        m_Highlights.resize(m_Listing->Count());
    m_Highlights[_raw_index] = _highlight;
}

void Model::ResetHighlights()
{
    m_Highlights.clear();
    m_Highlights.shrink_to_fit();
}

int Model::SoftFilteredCount() const noexcept
{
    if( !m_SoftFiltering.IsFiltering() )
        return SortedEntriesCount();
    return static_cast<int>(m_EntriesBySoftFiltering.size());
}

int Model::SortIndexForSoftFiltered(int _pos) const noexcept
{
    if( !m_SoftFiltering.IsFiltering() )
        return _pos;
    if( _pos < 0 || static_cast<size_t>(_pos) >= m_EntriesBySoftFiltering.size() )
        return -1;
    return static_cast<int>(m_EntriesBySoftFiltering[_pos]);
}

ExternalEntryKey Model::EntrySortKeysAtSortPosition(int _pos) const
{
    const auto item = EntryAtSortPosition(_pos);
    if( !item )
        throw std::invalid_argument("PanelData::EntrySortKeysAtSortPosition: invalid item position");
    return ExternalEntryKey{item, VolatileDataAtSortPosition(_pos)};
}

int Model::SortLowerBoundForEntrySortKeys(const ExternalEntryKey &_keys) const
{
    if( !_keys.is_valid() )
        return -1;

    // NOLINTNEXTLINE
    auto it = std::lower_bound(std::begin(m_EntriesByCustomSort),
                               std::end(m_EntriesByCustomSort),
                               _keys,
                               ExternalListingComparator(*m_Listing, m_VolatileData, m_CustomSortMode));
    if( it != std::end(m_EntriesByCustomSort) )
        return static_cast<int>(std::distance(std::begin(m_EntriesByCustomSort), it));
    return -1;
}

const Statistics &Model::Stats() const noexcept
{
    return m_Stats;
}

void Model::__InvariantCheck() const
{
    assert(m_Listing != nullptr);
    assert(m_VolatileData.size() == m_Listing->Count());
    assert(m_EntriesByRawName.size() == m_Listing->Count());
    assert(m_EntriesByCustomSort.size() <= m_Listing->Count());
    assert(m_EntriesBySoftFiltering.size() <= m_EntriesByCustomSort.size());
}

int Model::RawEntriesCount() const noexcept
{
    return m_Listing ? static_cast<int>(m_Listing->Count()) : 0;
}

int Model::SortedEntriesCount() const noexcept
{
    return static_cast<int>(m_EntriesByCustomSort.size());
}

} // namespace nc::panel::data
