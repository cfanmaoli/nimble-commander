// Copyright (C) 2015-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Listing.h"
#include "../include/VFS/Host.h"
#include "ListingInput.h"
#include <sys/param.h>
#include <Base/DispatchGroup.h>
#include <Base/UnorderedUtil.h>
#include <Base/mach_time.h>
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fmt/format.h>
#include <thread>

namespace nc::vfs {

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

using nc::base::variable_container;

// static_assert(sizeof(Listing) <= 824); // became 944 on Xcode15 ???
static_assert(std::is_move_constructible_v<ListingItem>);
static_assert(std::is_move_constructible_v<Listing::iterator>);

static bool BasicDirectoryCheck(std::string_view _str) noexcept
{
    if( _str.empty() )
        return false;
    if( _str.back() != '/' )
        return false;
    return true;
}

static void Validate(const ListingInput &_source)
{
    const bool use_arena = _source.HasFilenameArena();
    if( use_arena && !_source.filenames.empty() )
        throw std::logic_error("VFSListingInput validation failed: both filenames and filename_arena are populated");

    const size_t items_no = _source.ItemCount();

    if( _source.hosts.mode() == variable_container<>::type::sparse )
        throw std::logic_error("VFSListingInput validation failed: hosts can't be sparse");

    for( auto i = size_t(0), e = _source.hosts.size(); i != e; ++i )
        if( _source.hosts[i] == nullptr )
            throw std::logic_error("VFSListingInput validation failed: host can't be nullptr");

    if( _source.HasIndexedDirectories() ) {
        if( _source.directories.mode() == variable_container<>::type::sparse ||
            (_source.directories.mode() == variable_container<>::type::dense && !_source.directories.empty()) ||
            (_source.directories.mode() == variable_container<>::type::common && !_source.directories[0].empty()) )
            throw std::logic_error(
                "VFSListingInput validation failed: both directories and directory_table are populated");
        for( const auto &d : _source.directory_table )
            if( !BasicDirectoryCheck(d) )
                throw std::logic_error("VFSListingInput validation failed: invalid directory");
        if( _source.directory_indices.size() != items_no )
            throw std::logic_error("VFSListingInput validation failed: directory_indices amount is inconsistent");
        const size_t table_sz = _source.directory_table.size();
        for( const uint32_t idx : _source.directory_indices )
            if( idx >= table_sz )
                throw std::logic_error("VFSListingInput validation failed: directory index out of range");
    }
    else {
        if( _source.directories.mode() == variable_container<>::type::sparse )
            throw std::logic_error("VFSListingInput validation failed: directories can't be sparse");

        for( auto i = size_t(0), e = _source.directories.size(); i != e; ++i )
            if( !BasicDirectoryCheck(_source.directories[i]) )
                throw std::logic_error("VFSListingInput validation failed: invalid directory");
    }

    if( use_arena ) {
        if( _source.filename_offsets.front() != 0 || _source.filename_offsets.back() != _source.filename_arena.size() )
            throw std::logic_error("VFSListingInput validation failed: malformed filename_arena offsets");
        for( size_t i = 0; i != items_no; ++i ) {
            const uint32_t begin = _source.filename_offsets[i];
            const uint32_t end = _source.filename_offsets[i + 1];
            if( end <= begin + 1 || _source.filename_arena[end - 1] != '\0' )
                throw std::logic_error("VFSListingInput validation failed: filename can't be empty");
        }
    }
    else {
        for( auto &s : _source.filenames )
            if( s.empty() )
                throw std::logic_error("VFSListingInput validation failed: filename can't be empty");
    }

    if( _source.display_filenames.mode() == variable_container<>::type::common && items_no > 1 )
        throw std::logic_error("VFSListingInput validation failed: dispay_filenames can't be common");

    if( _source.sizes.mode() == variable_container<>::type::common && items_no > 1 )
        throw std::logic_error("VFSListingInput validation failed: sizes can't be common");

    if( _source.inodes.mode() == variable_container<>::type::common && items_no > 1 )
        throw std::logic_error("VFSListingInput validation failed: inodes can't be common");

    if( _source.symlinks.mode() == variable_container<>::type::common && items_no > 1 )
        throw std::logic_error("VFSListingInput validation failed: symlinks can't be common");

    if( _source.hosts.mode() == variable_container<>::type::dense && _source.hosts.size() != items_no )
        throw std::logic_error("VFSListingInput validation failed: hosts amount is inconsistent");

    if( !_source.HasIndexedDirectories() && _source.directories.mode() == variable_container<>::type::dense &&
        _source.directories.size() != items_no )
        throw std::logic_error("VFSListingInput validation failed: directories amount is inconsistent");

    if( _source.unix_modes.size() != items_no )
        throw std::logic_error("VFSListingInput validation failed: unix_modes amount is inconsistent");

    if( _source.unix_types.size() != items_no )
        throw std::logic_error("VFSListingInput validation failed: unix_types amount is inconsistent");
}

template <class C>
static void CompressIntoContiguous(C &_cont)
{
    if( _cont.mode() == variable_container<>::type::sparse && _cont.is_contiguous() )
        _cont.compress_contiguous();
}

static void Compress(ListingInput &_input)
{
    CompressIntoContiguous(_input.sizes);
    CompressIntoContiguous(_input.inodes);
    CompressIntoContiguous(_input.atimes);
    CompressIntoContiguous(_input.mtimes);
    CompressIntoContiguous(_input.ctimes);
    CompressIntoContiguous(_input.btimes);
    CompressIntoContiguous(_input.add_times);
    CompressIntoContiguous(_input.uids);
    CompressIntoContiguous(_input.gids);
    CompressIntoContiguous(_input.unix_flags);

    // TODO: generalize and move this into variable_container itself?
    // Compress dense hosts into a common one if all are the same
    if( _input.hosts.mode() == variable_container<>::type::dense && !_input.hosts.empty() ) {
        const auto first = _input.hosts[0];
        bool allsame = true;
        for( size_t i = 1, e = _input.hosts.size(); i < e; ++i ) {
            if( _input.hosts[i] != first ) {
                allsame = false;
                break;
            }
        }
        if( allsame ) {
            _input.hosts = variable_container<VFSHostPtr>{first};
        }
    }
}

Listing::Listing() = default;

Listing::~Listing()
{
    if( !m_FilenamesCF )
        return;
    for( size_t i = 0, e = m_ItemsCount; i != e; ++i )
        if( const CFStringRef s = m_FilenamesCF[i].load(std::memory_order_relaxed); s != nullptr )
            CFRelease(s);
}

static bool FitsInInt32(const time_t _t) noexcept
{
    return _t >= std::numeric_limits<int32_t>::min() && _t <= std::numeric_limits<int32_t>::max();
}

Listing::TimeColumn Listing::BuildTimeColumn(variable_container<time_t> &&_src, const unsigned _count)
{
    TimeColumn col;
    switch( _src.mode() ) {
        case variable_container<>::type::common:
            if( FitsInInt32(_src[0]) )
                col.storage = TimeColumn::Compact{static_cast<int32_t>(_src[0])};
            else
                col.storage = TimeColumn::Wide{_src[0]};
            return col;
        case variable_container<>::type::dense: {
            const auto src = _src.dense_values();
            // an empty dense container means "no such attribute" (e.g. a names-only listing)
            if( src.size() != _count )
                return col;
            bool all_fit = true;
            for( const time_t t : src ) {
                if( !FitsInInt32(t) ) {
                    all_fit = false;
                    break;
                }
            }
            if( all_fit ) {
                TimeColumn::Compact dst(variable_container<>::type::dense);
                dst.resize(_count);
                auto values = dst.dense_values();
                for( size_t i = 0; i != values.size(); ++i )
                    values[i] = static_cast<int32_t>(src[i]);
                col.storage = std::move(dst);
            }
            else {
                _src.shrink_to_fit();
                col.storage = std::move(_src);
            }
            return col;
        }
        case variable_container<>::type::sparse: {
            bool all_fit = true;
            for( size_t i = 0; i != _count; ++i ) {
                if( _src.has(i) && !FitsInInt32(_src[i]) ) {
                    all_fit = false;
                    break;
                }
            }
            if( all_fit ) {
                TimeColumn::Compact dst(variable_container<>::type::sparse);
                for( size_t i = 0; i != _count; ++i )
                    if( _src.has(i) )
                        dst.insert(i, static_cast<int32_t>(_src[i]));
                col.storage = std::move(dst);
            }
            else {
                col.storage = std::move(_src);
            }
            return col;
        }
    }
    return col;
}

base::intrusive_ptr<const Listing> Listing::Build(ListingInput &&_input)
{
    using clock = std::chrono::steady_clock;
    const auto perf_begin = clock::now();
    Validate(_input); // will throw an exception on error
    const auto perf_validated = clock::now();
    Compress(_input);
    const auto perf_compressed = clock::now();

    auto l = base::intrusive_ptr<Listing>{new Listing};
    l->m_ItemsCount = static_cast<unsigned>(_input.ItemCount());
    l->m_Title = std::move(_input.title);
    l->m_Hosts = std::move(_input.hosts);
    const auto trim = [](auto &_v) {
        if( _v.capacity() > _v.size() + (_v.size() / 16) )
            _v.shrink_to_fit();
    };
    if( _input.HasIndexedDirectories() ) {
        l->m_Directories.reset(variable_container<>::type::dense);
        l->m_DirectoryTable = std::move(_input.directory_table);
        l->m_DirectoryIndices = std::move(_input.directory_indices);
        trim(l->m_DirectoryTable);
        trim(l->m_DirectoryIndices);
    }
    else {
        l->m_Directories = std::move(_input.directories);
    }
    if( _input.HasFilenameArena() ) {
        l->m_FilenameArena = std::move(_input.filename_arena);
        l->m_FilenameOffsets = std::move(_input.filename_offsets);
        trim(l->m_FilenameArena);
        trim(l->m_FilenameOffsets);
    }
    else {
        size_t total_bytes = 0;
        for( const auto &s : _input.filenames )
            total_bytes += s.size() + 1;
        if( total_bytes > std::numeric_limits<uint32_t>::max() )
            throw std::length_error("VFSListing::Build: filename arena exceeds 4 GiB");
        l->m_FilenameArena.resize(total_bytes);
        l->m_FilenameOffsets.resize(static_cast<size_t>(l->m_ItemsCount) + 1);
        char *const arena = l->m_FilenameArena.data();
        uint32_t offset = 0;
        for( unsigned i = 0; i != l->m_ItemsCount; ++i ) {
            const auto &s = _input.filenames[i];
            l->m_FilenameOffsets[i] = offset;
            if( !s.empty() )
                std::memcpy(arena + offset, s.data(), s.size());
            arena[offset + s.size()] = '\0';
            offset += static_cast<uint32_t>(s.size() + 1);
        }
        l->m_FilenameOffsets[l->m_ItemsCount] = offset;
        _input.filenames.clear();
        _input.filenames.shrink_to_fit();
    }
    l->m_DisplayFilenames = std::move(_input.display_filenames);
    l->m_Sizes = std::move(_input.sizes);
    l->m_Inodes = std::move(_input.inodes);
    l->m_ATimes = BuildTimeColumn(std::move(_input.atimes), l->m_ItemsCount);
    l->m_BTimes = BuildTimeColumn(std::move(_input.btimes), l->m_ItemsCount);
    l->m_CTimes = BuildTimeColumn(std::move(_input.ctimes), l->m_ItemsCount);
    l->m_MTimes = BuildTimeColumn(std::move(_input.mtimes), l->m_ItemsCount);
    l->m_AddTimes = BuildTimeColumn(std::move(_input.add_times), l->m_ItemsCount);
    l->m_UnixModes = std::move(_input.unix_modes);
    l->m_UnixTypes = std::move(_input.unix_types);
    trim(l->m_UnixModes);
    trim(l->m_UnixTypes);
    // the attribute containers are grown by the same geometric vector growth
    l->m_UIDS = std::move(_input.uids);
    l->m_GIDS = std::move(_input.gids);
    l->m_UnixFlags = std::move(_input.unix_flags);
    l->m_Sizes.shrink_to_fit();
    l->m_Inodes.shrink_to_fit();
    l->m_UIDS.shrink_to_fit();
    l->m_GIDS.shrink_to_fit();
    l->m_UnixFlags.shrink_to_fit();
    l->m_Symlinks = std::move(_input.symlinks);
    l->m_Tags = std::move(_input.tags);
    if( !_input.no_xattrs.empty() && l->m_ItemsCount != 0 ) {
        const size_t expected_bytes = (static_cast<size_t>(l->m_ItemsCount) + 7) / 8;
        l->m_NoXAttrs = std::move(_input.no_xattrs);
        l->m_NoXAttrs.resize(expected_bytes, 0);
        if( const unsigned rem = l->m_ItemsCount & 7u; rem != 0 )
            l->m_NoXAttrs.back() &= static_cast<uint8_t>((1u << rem) - 1u);
        const bool any_set = std::ranges::any_of(l->m_NoXAttrs, [](const uint8_t _b) { return _b != 0; });
        if( !any_set ) {
            l->m_NoXAttrs.clear();
            l->m_NoXAttrs.shrink_to_fit();
        }
        else {
            trim(l->m_NoXAttrs);
        }
    }
    l->m_CreationTime = time(nullptr);
    l->m_CreationTicks = base::machtime();
    const auto perf_moved = clock::now();
    l->BuildFilenames();

    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        using namespace std::chrono;
        const auto perf_end = clock::now();
        const auto ms = [](auto _from, auto _to) {
            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
        };
        PerfLog("[perf] build n={} mem={:.1f}MB validate={:.1f}ms compress={:.1f}ms move={:.1f}ms "
                "filenames={:.1f}ms total={:.1f}ms",
                l->m_ItemsCount,
                static_cast<double>(l->ApproximateMemoryFootprint()) / (1024.0 * 1024.0),
                ms(perf_begin, perf_validated),
                ms(perf_validated, perf_compressed),
                ms(perf_compressed, perf_moved),
                ms(perf_moved, perf_end),
                ms(perf_begin, perf_end));
    }

    return l;
}

static base::CFString UTF8WithFallback(const std::string_view _s)
{
    base::CFString s(_s);
    if( !s )
        s = base::CFString(_s, kCFStringEncodingMacRoman);
    return s;
}

base::intrusive_ptr<const Listing>
Listing::ProducePatchedListing(const Listing &_base,
                               std::span<const unsigned> _removed,
                               const std::vector<base::intrusive_ptr<const Listing>> &_appended)
{
    using nc::base::variable_container;
    const auto is_dense_or_common = [](const auto &_c) {
        return _c.mode() == variable_container<>::type::dense || _c.mode() == variable_container<>::type::common;
    };
    // An empty container simply means "the listing doesn't carry this attribute" -
    // that's patchable, the result just stays empty.
    const auto is_patchable = [&](const auto &_c) { return _c.empty() || is_dense_or_common(_c); };

    const auto bail = [](const char *_why) -> base::intrusive_ptr<const Listing> {
        if( std::getenv("NC_PERF_LOG") != nullptr )
            PerfLog("[perf] patch.fallback {}", _why);
        return nullptr;
    };
    for( const auto &l : _appended )
        if( !l )
            return bail("null appended");
    // the uniform shape is the one that is worth patching in bulk
    if( !_base.HasCommonHost() || !_base.HasCommonDirectory() )
        return bail("not uniform");
    if( !is_patchable(_base.m_Sizes) || !is_patchable(_base.m_Inodes) || !is_patchable(_base.m_ATimes) ||
        !is_patchable(_base.m_MTimes) || !is_patchable(_base.m_CTimes) || !is_patchable(_base.m_BTimes) ||
        !is_patchable(_base.m_UIDS) || !is_patchable(_base.m_GIDS) || !is_patchable(_base.m_UnixFlags) )
        return bail("sparse attributes");

    unsigned appended_count = 0;
    size_t appended_arena_bytes = 0;
    for( const auto &l : _appended ) {
        appended_count += l->m_ItemsCount;
        appended_arena_bytes += l->m_FilenameArena.size();
    }
    const unsigned old_count = _base.m_ItemsCount;
    if( _removed.size() > old_count )
        return bail("removed more than there are");
    const unsigned new_count = old_count - static_cast<unsigned>(_removed.size()) + appended_count;
    const unsigned retained_count = new_count - appended_count;

    size_t retained_arena_bytes = _base.m_FilenameArena.size();
    for( const unsigned r : _removed ) {
        if( r >= old_count )
            return bail("removed index out of range");
        retained_arena_bytes -= static_cast<size_t>(_base.m_FilenameOffsets[r + 1] - _base.m_FilenameOffsets[r]);
    }
    const size_t total_arena_bytes = retained_arena_bytes + appended_arena_bytes;
    if( total_arena_bytes > std::numeric_limits<uint32_t>::max() )
        return bail("filename arena exceeds 4 GiB");

    auto l = base::intrusive_ptr<Listing>{new Listing};
    l->m_ItemsCount = new_count;
    l->m_Title = _base.m_Title;
    l->m_CreationTime = _base.m_CreationTime;
    l->m_CreationTicks = base::machtime();
    l->m_Hosts = _base.m_Hosts;
    l->m_Directories = _base.m_Directories;
    l->m_DisplayFilenamesCF = variable_container<base::CFString>(variable_container<>::type::sparse);
    // the default-constructed containers are in the "common" mode with a single value - mark the
    // ones we fill sparsely as sparse instead, so absent entries report as absent
    l->m_DisplayFilenames = variable_container<std::string>(variable_container<>::type::sparse);
    l->m_Symlinks = variable_container<std::string>(variable_container<>::type::sparse);
    l->m_AddTimes = TimeColumn{};

    l->m_FilenameArena.resize(total_arena_bytes);
    l->m_FilenameOffsets.resize(static_cast<size_t>(new_count) + 1);
    l->m_FilenamesCF = std::make_unique<std::atomic<CFStringRef>[]>(new_count);
    for( unsigned i = 0; i != new_count; ++i )
        l->m_FilenamesCF[i].store(nullptr, std::memory_order_relaxed);
    l->m_ExtensionOffsets = std::make_unique<uint16_t[]>(new_count);
    l->m_UnixModes = std::vector<mode_t>(new_count);
    l->m_UnixTypes = std::vector<uint8_t>(new_count);

    // Helper to copy contiguous surviving spans [run_begin, run_end) between removed indices.
    const auto for_each_surviving_run = [&](auto &&_fn) {
        unsigned run_begin = 0;
        unsigned dst_offset = 0;
        for( const unsigned rem : _removed ) {
            if( rem > run_begin ) {
                const unsigned run_len = rem - run_begin;
                _fn(run_begin, dst_offset, run_len);
                dst_offset += run_len;
            }
            run_begin = rem + 1;
        }
        if( run_begin < old_count )
            _fn(run_begin, dst_offset, old_count - run_begin);
    };

    // Copy filenames arena + offsets + plain per-entry arrays using bulk memcpy per surviving run.
    uint32_t arena_pos = 0;
    const bool base_has_cf = _base.m_FilenamesCF != nullptr;
    if( _removed.empty() ) {
        if( !_base.m_FilenameArena.empty() )
            std::memcpy(l->m_FilenameArena.data(), _base.m_FilenameArena.data(), _base.m_FilenameArena.size());
        arena_pos = static_cast<uint32_t>(_base.m_FilenameArena.size());
        if( old_count != 0 ) {
            std::memcpy(l->m_FilenameOffsets.data(),
                        _base.m_FilenameOffsets.data(),
                        static_cast<size_t>(old_count) * sizeof(uint32_t));
            std::memcpy(l->m_ExtensionOffsets.get(),
                        _base.m_ExtensionOffsets.get(),
                        static_cast<size_t>(old_count) * sizeof(uint16_t));
            std::memcpy(
                l->m_UnixModes.data(), _base.m_UnixModes.data(), static_cast<size_t>(old_count) * sizeof(mode_t));
            std::memcpy(
                l->m_UnixTypes.data(), _base.m_UnixTypes.data(), static_cast<size_t>(old_count) * sizeof(uint8_t));
            if( base_has_cf ) {
                for( unsigned src = 0; src != old_count; ++src ) {
                    if( const CFStringRef cached = _base.m_FilenamesCF[src].load(std::memory_order_acquire);
                        cached != nullptr ) {
                        CFRetain(cached);
                        l->m_FilenamesCF[src].store(cached, std::memory_order_relaxed);
                    }
                }
            }
        }
    }
    else {
        for_each_surviving_run([&](const unsigned _src_begin, const unsigned _dst_begin, const unsigned _len) {
            const uint32_t src_arena_begin = _base.m_FilenameOffsets[_src_begin];
            const uint32_t src_arena_end = _base.m_FilenameOffsets[_src_begin + _len];
            const uint32_t bytes = src_arena_end - src_arena_begin;
            if( bytes != 0 )
                std::memcpy(
                    l->m_FilenameArena.data() + arena_pos, _base.m_FilenameArena.data() + src_arena_begin, bytes);
            for( unsigned k = 0; k != _len; ++k )
                l->m_FilenameOffsets[_dst_begin + k] =
                    arena_pos + (_base.m_FilenameOffsets[_src_begin + k] - src_arena_begin);
            arena_pos += bytes;

            std::memcpy(l->m_ExtensionOffsets.get() + _dst_begin,
                        _base.m_ExtensionOffsets.get() + _src_begin,
                        static_cast<size_t>(_len) * sizeof(uint16_t));
            std::memcpy(l->m_UnixModes.data() + _dst_begin,
                        _base.m_UnixModes.data() + _src_begin,
                        static_cast<size_t>(_len) * sizeof(mode_t));
            std::memcpy(l->m_UnixTypes.data() + _dst_begin,
                        _base.m_UnixTypes.data() + _src_begin,
                        static_cast<size_t>(_len) * sizeof(uint8_t));
            if( base_has_cf ) {
                for( unsigned k = 0; k != _len; ++k ) {
                    if( const CFStringRef cached = _base.m_FilenamesCF[_src_begin + k].load(std::memory_order_acquire);
                        cached != nullptr ) {
                        CFRetain(cached);
                        l->m_FilenamesCF[_dst_begin + k].store(cached, std::memory_order_relaxed);
                    }
                }
            }
        });
    }

    if( !_base.m_Symlinks.empty() ) {
        unsigned d = 0;
        size_t rp = 0;
        for( unsigned s = 0; s != old_count; ++s ) {
            if( rp < _removed.size() && _removed[rp] == s ) {
                ++rp;
                continue;
            }
            if( _base.m_Symlinks.has(s) )
                l->m_Symlinks.insert(d, _base.m_Symlinks[s]);
            ++d;
        }
    }

    if( !_base.m_DisplayFilenames.empty() ) {
        unsigned d = 0;
        size_t rp = 0;
        for( unsigned s = 0; s != old_count; ++s ) {
            if( rp < _removed.size() && _removed[rp] == s ) {
                ++rp;
                continue;
            }
            if( _base.m_DisplayFilenames.has(s) ) {
                l->m_DisplayFilenames.insert(d, _base.m_DisplayFilenames[s]);
                l->m_DisplayFilenamesCF.insert(d,
                                               _base.m_DisplayFilenamesCF.has(s)
                                                   ? _base.m_DisplayFilenamesCF[s]
                                                   : UTF8WithFallback(_base.m_DisplayFilenames[s]));
            }
            ++d;
        }
    }

    if( !_base.m_Tags.empty() ) {
        for( const auto &[old_idx, tags] : _base.m_Tags ) {
            if( old_idx >= old_count )
                continue;
            const auto lb = std::ranges::lower_bound(_removed, static_cast<unsigned>(old_idx));
            if( lb != _removed.end() && *lb == old_idx )
                continue;
            const auto dropped_before = static_cast<size_t>(lb - _removed.begin());
            l->m_Tags.emplace(old_idx - dropped_before, tags);
        }
    }

    // the attribute containers are dense (or common) - copy them in bulk
    const auto patch_dense = [&](auto &_dst, const auto &_src) {
        using value_type = typename std::decay_t<decltype(_dst)>::value_type;
        if( _src.mode() == variable_container<>::type::common ) {
            _dst.reset(variable_container<>::type::dense);
            _dst.resize(new_count);
            std::ranges::fill(_dst.dense_values(), _src[0]);
            return;
        }
        const auto src_values = _src.dense_values();
        if( src_values.size() != old_count ) {
            // the listing doesn't actually carry this attribute for the entries
            _dst = variable_container<value_type>(variable_container<>::type::sparse);
            return;
        }
        _dst.reset(variable_container<>::type::dense);
        _dst.resize(new_count);
        auto dst_values = _dst.dense_values();
        if( _removed.empty() ) {
            if( old_count != 0 )
                std::copy_n(src_values.begin(), old_count, dst_values.begin());
            return;
        }
        for_each_surviving_run([&](const unsigned _src_begin, const unsigned _dst_begin, const unsigned _len) {
            std::copy_n(src_values.begin() + _src_begin, _len, dst_values.begin() + _dst_begin);
        });
    };
    const auto column_needs_wide = [&](const TimeColumn Listing::*_col) {
        if( !(_base.*_col).is_compact() )
            return true;
        for( const auto &al : _appended )
            if( !(al.get()->*_col).is_compact() )
                return true;
        return false;
    };
    const auto patch_time_dense = [&](TimeColumn &_dst, const TimeColumn &_src, const bool _wide) {
        auto make_empty = [&] {
            if( _wide )
                _dst.storage = TimeColumn::Wide(variable_container<>::type::sparse);
            else
                _dst.storage = TimeColumn::Compact(variable_container<>::type::sparse);
        };
        if( _src.empty() ) {
            make_empty();
            return;
        }
        if( _src.mode() == variable_container<>::type::common ) {
            const time_t value = _src.at(0);
            if( _wide ) {
                TimeColumn::Wide dst(variable_container<>::type::dense);
                dst.resize(new_count);
                std::fill_n(dst.dense_values().begin(), retained_count, value);
                _dst.storage = std::move(dst);
            }
            else {
                TimeColumn::Compact dst(variable_container<>::type::dense);
                dst.resize(new_count);
                std::fill_n(dst.dense_values().begin(), retained_count, static_cast<int32_t>(value));
                _dst.storage = std::move(dst);
            }
            return;
        }
        if( _src.dense_size() != old_count ) {
            make_empty();
            return;
        }
        auto copy_runs = [&](const auto &_src_values, auto &_dst_values) {
            if( _removed.empty() ) {
                if( old_count != 0 )
                    std::copy_n(_src_values.begin(), old_count, _dst_values.begin());
                return;
            }
            for_each_surviving_run([&](const unsigned _src_begin, const unsigned _dst_begin, const unsigned _len) {
                std::copy_n(_src_values.begin() + _src_begin, _len, _dst_values.begin() + _dst_begin);
            });
        };
        if( _wide ) {
            TimeColumn::Wide dst(variable_container<>::type::dense);
            dst.resize(new_count);
            auto dst_values = dst.dense_values();
            if( const auto *compact = std::get_if<TimeColumn::Compact>(&_src.storage) )
                copy_runs(compact->dense_values(), dst_values);
            else
                copy_runs(std::get<TimeColumn::Wide>(_src.storage).dense_values(), dst_values);
            _dst.storage = std::move(dst);
        }
        else {
            TimeColumn::Compact dst(variable_container<>::type::dense);
            dst.resize(new_count);
            auto dst_values = dst.dense_values();
            copy_runs(std::get<TimeColumn::Compact>(_src.storage).dense_values(), dst_values);
            _dst.storage = std::move(dst);
        }
    };
    patch_dense(l->m_Sizes, _base.m_Sizes);
    patch_dense(l->m_Inodes, _base.m_Inodes);
    patch_time_dense(l->m_ATimes, _base.m_ATimes, column_needs_wide(&Listing::m_ATimes));
    patch_time_dense(l->m_MTimes, _base.m_MTimes, column_needs_wide(&Listing::m_MTimes));
    patch_time_dense(l->m_CTimes, _base.m_CTimes, column_needs_wide(&Listing::m_CTimes));
    patch_time_dense(l->m_BTimes, _base.m_BTimes, column_needs_wide(&Listing::m_BTimes));
    patch_dense(l->m_UIDS, _base.m_UIDS);
    patch_dense(l->m_GIDS, _base.m_GIDS);
    patch_dense(l->m_UnixFlags, _base.m_UnixFlags);
    const bool add_times_wide = column_needs_wide(&Listing::m_AddTimes);
    if( add_times_wide )
        l->m_AddTimes.storage = TimeColumn::Wide(variable_container<>::type::sparse);
    else
        l->m_AddTimes.storage = TimeColumn::Compact(variable_container<>::type::sparse);
    if( !_base.m_AddTimes.empty() ) {
        bool dense_add_times =
            is_dense_or_common(_base.m_AddTimes) && (_base.m_AddTimes.mode() == variable_container<>::type::common ||
                                                     _base.m_AddTimes.dense_size() == old_count);
        if( dense_add_times ) {
            for( const auto &al : _appended ) {
                const bool chunk_dense = al->m_ItemsCount == 0 ||
                                         al->m_AddTimes.mode() == variable_container<>::type::common ||
                                         (al->m_AddTimes.mode() == variable_container<>::type::dense &&
                                          al->m_AddTimes.dense_size() == al->m_ItemsCount);
                if( !chunk_dense ) {
                    dense_add_times = false;
                    break;
                }
            }
        }
        if( dense_add_times ) {
            patch_time_dense(l->m_AddTimes, _base.m_AddTimes, add_times_wide);
        }
        else {
            unsigned d = 0;
            size_t rp = 0;
            for( unsigned s = 0; s != old_count; ++s ) {
                if( rp < _removed.size() && _removed[rp] == s ) {
                    ++rp;
                    continue;
                }
                if( _base.m_AddTimes.has(s) ) {
                    if( add_times_wide )
                        std::get<TimeColumn::Wide>(l->m_AddTimes.storage).insert(d, _base.m_AddTimes.at(s));
                    else
                        std::get<TimeColumn::Compact>(l->m_AddTimes.storage)
                            .insert(d, static_cast<int32_t>(_base.m_AddTimes.at(s)));
                }
                ++d;
            }
        }
    }

    bool any_no_xattrs = !_base.m_NoXAttrs.empty();
    if( !any_no_xattrs ) {
        for( const auto &al : _appended ) {
            if( !al->m_NoXAttrs.empty() ) {
                any_no_xattrs = true;
                break;
            }
        }
    }
    if( any_no_xattrs && new_count != 0 ) {
        l->m_NoXAttrs.assign((static_cast<size_t>(new_count) + 7) / 8, 0);
        if( !_base.m_NoXAttrs.empty() && retained_count != 0 ) {
            if( _removed.empty() ) {
                const size_t full_bytes = static_cast<size_t>(old_count) / 8;
                if( full_bytes != 0 )
                    std::memcpy(l->m_NoXAttrs.data(), _base.m_NoXAttrs.data(), full_bytes);
                const unsigned rem = old_count & 7u;
                if( rem != 0 ) {
                    const auto mask = static_cast<uint8_t>((1u << rem) - 1u);
                    l->m_NoXAttrs[full_bytes] = static_cast<uint8_t>(_base.m_NoXAttrs[full_bytes] & mask);
                }
            }
            else {
                for_each_surviving_run([&](const unsigned _src_begin, const unsigned _dst_begin, const unsigned _len) {
                    for( unsigned k = 0; k != _len; ++k ) {
                        const unsigned s = _src_begin + k;
                        if( ((_base.m_NoXAttrs[s >> 3] >> (s & 7u)) & 1u) != 0 ) {
                            const unsigned d = _dst_begin + k;
                            l->m_NoXAttrs[d >> 3] |= static_cast<uint8_t>(1u << (d & 7u));
                        }
                    }
                });
            }
        }
    }

    // Bulk-copy helpers for appended chunks (dispatch once per chunk instead of per entry).
    const auto append_dense =
        [](auto &_dst, const auto &_src, const unsigned _dst_begin, const unsigned _count, const auto _default_val) {
            if( _dst.mode() != variable_container<>::type::dense )
                return;
            auto dst_span = _dst.dense_values().subspan(_dst_begin, _count);
            if( _src.mode() == variable_container<>::type::dense && _src.size() == _count ) {
                std::copy_n(_src.dense_values().begin(), _count, dst_span.begin());
            }
            else if( _src.mode() == variable_container<>::type::common ) {
                std::ranges::fill(dst_span, _src[0]);
            }
            else if( _src.empty() ) {
                std::ranges::fill(dst_span, _default_val);
            }
            else {
                for( unsigned i = 0; i != _count; ++i )
                    dst_span[i] = _src.has(i) ? _src[i] : _default_val;
            }
        };
    const auto append_time =
        [](TimeColumn &_dst, const TimeColumn &_src, const unsigned _dst_begin, const unsigned _count) {
            if( auto *dst_compact = std::get_if<TimeColumn::Compact>(&_dst.storage) ) {
                if( dst_compact->mode() == variable_container<>::type::dense ) {
                    auto dst_span = dst_compact->dense_values().subspan(_dst_begin, _count);
                    if( _src.empty() ) {
                        std::ranges::fill(dst_span, int32_t{0});
                    }
                    else if( _src.mode() == variable_container<>::type::common ) {
                        std::ranges::fill(dst_span, static_cast<int32_t>(_src.at(0)));
                    }
                    else if( const auto *src_compact = std::get_if<TimeColumn::Compact>(&_src.storage);
                             src_compact != nullptr && src_compact->mode() == variable_container<>::type::dense &&
                             src_compact->size() == _count ) {
                        std::copy_n(src_compact->dense_values().begin(), _count, dst_span.begin());
                    }
                    else {
                        for( unsigned i = 0; i != _count; ++i )
                            dst_span[i] = _src.has(i) ? static_cast<int32_t>(_src.at(i)) : int32_t{0};
                    }
                }
                else if( dst_compact->mode() == variable_container<>::type::sparse && !_src.empty() ) {
                    for( unsigned i = 0; i != _count; ++i )
                        if( _src.has(i) )
                            dst_compact->insert(_dst_begin + i, static_cast<int32_t>(_src.at(i)));
                }
            }
            else {
                auto &dst_wide = std::get<TimeColumn::Wide>(_dst.storage);
                if( dst_wide.mode() == variable_container<>::type::dense ) {
                    auto dst_span = dst_wide.dense_values().subspan(_dst_begin, _count);
                    if( _src.empty() ) {
                        std::ranges::fill(dst_span, time_t{0});
                    }
                    else if( _src.mode() == variable_container<>::type::common ) {
                        std::ranges::fill(dst_span, _src.at(0));
                    }
                    else if( const auto *src_wide = std::get_if<TimeColumn::Wide>(&_src.storage);
                             src_wide != nullptr && src_wide->mode() == variable_container<>::type::dense &&
                             src_wide->size() == _count ) {
                        std::copy_n(src_wide->dense_values().begin(), _count, dst_span.begin());
                    }
                    else if( const auto *src_compact = std::get_if<TimeColumn::Compact>(&_src.storage);
                             src_compact != nullptr && src_compact->mode() == variable_container<>::type::dense &&
                             src_compact->size() == _count ) {
                        const auto src_span = src_compact->dense_values();
                        for( unsigned i = 0; i != _count; ++i )
                            dst_span[i] = static_cast<time_t>(src_span[i]);
                    }
                    else {
                        for( unsigned i = 0; i != _count; ++i )
                            dst_span[i] = _src.has(i) ? _src.at(i) : time_t{0};
                    }
                }
                else if( dst_wide.mode() == variable_container<>::type::sparse && !_src.empty() ) {
                    for( unsigned i = 0; i != _count; ++i )
                        if( _src.has(i) )
                            dst_wide.insert(_dst_begin + i, _src.at(i));
                }
            }
        };

    // and now the appended entries
    unsigned appended_dst = retained_count;
    for( const auto &app_listing : _appended ) {
        const Listing &al = *app_listing;
        const unsigned chunk_base = appended_dst;
        const unsigned count = al.m_ItemsCount;
        if( count == 0 )
            continue;
        if( !al.m_FilenameArena.empty() )
            std::memcpy(l->m_FilenameArena.data() + arena_pos, al.m_FilenameArena.data(), al.m_FilenameArena.size());
        for( unsigned i = 0; i != count; ++i )
            l->m_FilenameOffsets[chunk_base + i] = arena_pos + al.m_FilenameOffsets[i];
        arena_pos += static_cast<uint32_t>(al.m_FilenameArena.size());

        if( al.m_ExtensionOffsets )
            std::memcpy(l->m_ExtensionOffsets.get() + chunk_base,
                        al.m_ExtensionOffsets.get(),
                        static_cast<size_t>(count) * sizeof(uint16_t));
        else
            std::fill_n(l->m_ExtensionOffsets.get() + chunk_base, count, uint16_t{0});
        std::memcpy(
            l->m_UnixModes.data() + chunk_base, al.m_UnixModes.data(), static_cast<size_t>(count) * sizeof(mode_t));
        std::memcpy(
            l->m_UnixTypes.data() + chunk_base, al.m_UnixTypes.data(), static_cast<size_t>(count) * sizeof(uint8_t));

        append_dense(l->m_Sizes, al.m_Sizes, chunk_base, count, std::numeric_limits<uint64_t>::max());
        append_dense(l->m_Inodes, al.m_Inodes, chunk_base, count, uint64_t{0});
        append_time(l->m_ATimes, al.m_ATimes, chunk_base, count);
        append_time(l->m_MTimes, al.m_MTimes, chunk_base, count);
        append_time(l->m_CTimes, al.m_CTimes, chunk_base, count);
        append_time(l->m_BTimes, al.m_BTimes, chunk_base, count);
        append_dense(l->m_UIDS, al.m_UIDS, chunk_base, count, uid_t{0});
        append_dense(l->m_GIDS, al.m_GIDS, chunk_base, count, gid_t{0});
        append_dense(l->m_UnixFlags, al.m_UnixFlags, chunk_base, count, uint32_t{0});
        append_time(l->m_AddTimes, al.m_AddTimes, chunk_base, count);

        if( any_no_xattrs && !al.m_NoXAttrs.empty() ) {
            if( (chunk_base & 7u) == 0 ) {
                const size_t full_bytes = static_cast<size_t>(count) / 8;
                if( full_bytes != 0 )
                    std::memcpy(l->m_NoXAttrs.data() + (chunk_base >> 3), al.m_NoXAttrs.data(), full_bytes);
                for( unsigned i = static_cast<unsigned>(full_bytes * 8); i != count; ++i ) {
                    if( ((al.m_NoXAttrs[i >> 3] >> (i & 7u)) & 1u) != 0 ) {
                        const unsigned d = chunk_base + i;
                        l->m_NoXAttrs[d >> 3] |= static_cast<uint8_t>(1u << (d & 7u));
                    }
                }
            }
            else {
                for( unsigned i = 0; i != count; ++i ) {
                    if( ((al.m_NoXAttrs[i >> 3] >> (i & 7u)) & 1u) != 0 ) {
                        const unsigned d = chunk_base + i;
                        l->m_NoXAttrs[d >> 3] |= static_cast<uint8_t>(1u << (d & 7u));
                    }
                }
            }
        }

        if( al.m_FilenamesCF != nullptr ) {
            for( unsigned i = 0; i != count; ++i ) {
                if( const CFStringRef cached = al.m_FilenamesCF[i].load(std::memory_order_acquire);
                    cached != nullptr ) {
                    CFRetain(cached);
                    l->m_FilenamesCF[chunk_base + i].store(cached, std::memory_order_relaxed);
                }
            }
        }
        if( !al.m_Symlinks.empty() ) {
            for( unsigned i = 0; i != count; ++i )
                if( al.m_Symlinks.has(i) )
                    l->m_Symlinks.insert(chunk_base + i, al.m_Symlinks[i]);
        }
        if( !al.m_DisplayFilenames.empty() ) {
            for( unsigned i = 0; i != count; ++i ) {
                if( al.m_DisplayFilenames.has(i) ) {
                    l->m_DisplayFilenames.insert(chunk_base + i, al.m_DisplayFilenames[i]);
                    l->m_DisplayFilenamesCF.insert(chunk_base + i,
                                                   al.m_DisplayFilenamesCF.has(i)
                                                       ? al.m_DisplayFilenamesCF[i]
                                                       : UTF8WithFallback(al.m_DisplayFilenames[i]));
                }
            }
        }
        if( !al.m_Tags.empty() ) {
            for( const auto &[idx, tags] : al.m_Tags )
                if( idx < count )
                    l->m_Tags.emplace(chunk_base + idx, tags);
        }
        appended_dst += count;
    }
    l->m_FilenameOffsets[new_count] = arena_pos;
    return l;
}

ListingInput Listing::Compose(const std::vector<base::intrusive_ptr<const Listing>> &_listings)
{
    size_t total_items = 0;
    size_t total_arena_bytes = 0;
    bool all_have_size = true;
    bool all_have_inode = true;
    bool all_have_atime = true;
    bool all_have_mtime = true;
    bool all_have_ctime = true;
    bool all_have_btime = true;
    bool all_have_add_time = true;
    bool all_have_uid = true;
    bool all_have_gid = true;
    bool all_have_unix_flags = true;
    bool any_no_xattrs = false;
    VFSHostPtr common_host;
    bool host_is_common = true;

    const auto column_covers_all = [](const auto &_col, const unsigned _count) -> bool {
        if( _count == 0 )
            return true;
        if( _col.mode() == variable_container<>::type::common )
            return true;
        if( _col.mode() == variable_container<>::type::dense )
            return _col.size() == _count;
        return _col.size() == _count && _col.is_contiguous();
    };
    const auto time_covers_all = [](const TimeColumn &_col, const unsigned _count) -> bool {
        if( _count == 0 )
            return true;
        if( _col.mode() == variable_container<>::type::common )
            return true;
        if( _col.mode() == variable_container<>::type::dense )
            return _col.dense_size() == _count;
        if( _col.empty() )
            return false;
        for( unsigned i = 0; i != _count; ++i )
            if( !_col.has(i) )
                return false;
        return true;
    };

    for( const auto &listing_ptr : _listings ) {
        const Listing &listing = *listing_ptr;
        const unsigned count = listing.Count();
        if( count == 0 )
            continue;
        total_items += count;
        total_arena_bytes += listing.m_FilenameArena.size();
        if( !listing.m_NoXAttrs.empty() )
            any_no_xattrs = true;
        if( all_have_size && !column_covers_all(listing.m_Sizes, count) )
            all_have_size = false;
        if( all_have_inode && !column_covers_all(listing.m_Inodes, count) )
            all_have_inode = false;
        if( all_have_atime && !time_covers_all(listing.m_ATimes, count) )
            all_have_atime = false;
        if( all_have_mtime && !time_covers_all(listing.m_MTimes, count) )
            all_have_mtime = false;
        if( all_have_ctime && !time_covers_all(listing.m_CTimes, count) )
            all_have_ctime = false;
        if( all_have_btime && !time_covers_all(listing.m_BTimes, count) )
            all_have_btime = false;
        if( all_have_add_time && !time_covers_all(listing.m_AddTimes, count) )
            all_have_add_time = false;
        if( all_have_uid && !column_covers_all(listing.m_UIDS, count) )
            all_have_uid = false;
        if( all_have_gid && !column_covers_all(listing.m_GIDS, count) )
            all_have_gid = false;
        if( all_have_unix_flags && !column_covers_all(listing.m_UnixFlags, count) )
            all_have_unix_flags = false;
        if( host_is_common ) {
            if( listing.HasCommonHost() ) {
                const VFSHostPtr &h = listing.Host();
                if( common_host == nullptr )
                    common_host = h;
                else if( common_host != h )
                    host_is_common = false;
            }
            else {
                for( unsigned i = 0; i != count; ++i ) {
                    const VFSHostPtr &h = listing.Host(i);
                    if( common_host == nullptr )
                        common_host = h;
                    else if( common_host != h ) {
                        host_is_common = false;
                        break;
                    }
                }
            }
        }
    }

    ListingInput result;
    result.display_filenames.reset(variable_container<>::type::sparse);
    result.symlinks.reset(variable_container<>::type::sparse);

    if( total_items == 0 ) {
        result.hosts.reset(variable_container<>::type::dense);
        result.directories.reset(variable_container<>::type::dense);
        result.sizes.reset(variable_container<>::type::sparse);
        result.inodes.reset(variable_container<>::type::sparse);
        result.atimes.reset(variable_container<>::type::sparse);
        result.mtimes.reset(variable_container<>::type::sparse);
        result.ctimes.reset(variable_container<>::type::sparse);
        result.btimes.reset(variable_container<>::type::sparse);
        result.add_times.reset(variable_container<>::type::sparse);
        result.uids.reset(variable_container<>::type::sparse);
        result.gids.reset(variable_container<>::type::sparse);
        result.unix_flags.reset(variable_container<>::type::sparse);
        return result;
    }

    if( host_is_common && common_host != nullptr ) {
        result.hosts = variable_container<VFSHostPtr>{common_host};
    }
    else {
        result.hosts.reset(variable_container<>::type::dense);
        result.hosts.resize(total_items);
    }

    const bool use_arena = total_arena_bytes <= std::numeric_limits<uint32_t>::max();
    if( use_arena ) {
        result.filename_arena.resize(total_arena_bytes);
        result.filename_offsets.resize(total_items + 1);
    }
    else {
        result.filenames.reserve(total_items);
    }
    result.directory_indices.resize(total_items);
    result.unix_modes.resize(total_items);
    result.unix_types.resize(total_items);

    const auto init_col = [&](auto &_col, const bool _dense) {
        if( _dense ) {
            _col.reset(variable_container<>::type::dense);
            _col.resize(total_items);
        }
        else {
            _col.reset(variable_container<>::type::sparse);
        }
    };
    init_col(result.sizes, all_have_size);
    init_col(result.inodes, all_have_inode);
    init_col(result.atimes, all_have_atime);
    init_col(result.mtimes, all_have_mtime);
    init_col(result.ctimes, all_have_ctime);
    init_col(result.btimes, all_have_btime);
    init_col(result.add_times, all_have_add_time);
    init_col(result.uids, all_have_uid);
    init_col(result.gids, all_have_gid);
    init_col(result.unix_flags, all_have_unix_flags);
    if( any_no_xattrs )
        result.ResizeNoXAttrs(total_items);

    ankerl::unordered_dense::map<std::string, uint32_t, UnorderedStringHashEqual, UnorderedStringHashEqual> dir_to_id;
    const auto intern_dir = [&](const std::string &_dir) -> uint32_t {
        if( const auto it = dir_to_id.find(_dir); it != dir_to_id.end() )
            return it->second;
        const auto id = static_cast<uint32_t>(result.directory_table.size());
        result.directory_table.push_back(_dir);
        dir_to_id.emplace(_dir, id);
        return id;
    };

    const auto copy_scalar_col = [](auto &_dst, const auto &_src, const size_t _base, const unsigned _count) {
        if( _dst.mode() == variable_container<>::type::dense ) {
            auto dst_span = _dst.dense_values().subspan(_base, _count);
            if( _src.mode() == variable_container<>::type::dense && _src.size() == _count ) {
                std::copy_n(_src.dense_values().begin(), _count, dst_span.begin());
            }
            else if( _src.mode() == variable_container<>::type::common ) {
                std::ranges::fill(dst_span, _src[0]);
            }
            else {
                for( unsigned i = 0; i != _count; ++i )
                    dst_span[i] = _src[i];
            }
        }
        else if( !_src.empty() ) {
            for( unsigned i = 0; i != _count; ++i )
                if( _src.has(i) )
                    _dst.insert(_base + i, _src[i]);
        }
    };
    const auto copy_time_col =
        [](variable_container<time_t> &_dst, const TimeColumn &_src, const size_t _base, const unsigned _count) {
            if( _dst.mode() == variable_container<>::type::dense ) {
                auto dst_span = _dst.dense_values().subspan(_base, _count);
                if( _src.mode() == variable_container<>::type::common ) {
                    std::ranges::fill(dst_span, _src.at(0));
                }
                else if( const auto *w = std::get_if<TimeColumn::Wide>(&_src.storage);
                         w != nullptr && w->mode() == variable_container<>::type::dense && w->size() == _count ) {
                    std::copy_n(w->dense_values().begin(), _count, dst_span.begin());
                }
                else if( const auto *c = std::get_if<TimeColumn::Compact>(&_src.storage);
                         c != nullptr && c->mode() == variable_container<>::type::dense && c->size() == _count ) {
                    const auto src_span = c->dense_values();
                    for( unsigned i = 0; i != _count; ++i )
                        dst_span[i] = static_cast<time_t>(src_span[i]);
                }
                else {
                    for( unsigned i = 0; i != _count; ++i )
                        dst_span[i] = _src.at(i);
                }
            }
            else if( !_src.empty() ) {
                for( unsigned i = 0; i != _count; ++i )
                    if( _src.has(i) )
                        _dst.insert(_base + i, _src.at(i));
            }
        };

    size_t base_idx = 0;
    uint32_t arena_pos = 0;
    std::vector<uint32_t> dir_remap;
    for( const auto &listing_ptr : _listings ) {
        const Listing &listing = *listing_ptr;
        const unsigned count = listing.Count();
        if( count == 0 )
            continue;

        if( use_arena ) {
            if( !listing.m_FilenameArena.empty() )
                std::memcpy(result.filename_arena.data() + arena_pos,
                            listing.m_FilenameArena.data(),
                            listing.m_FilenameArena.size());
            for( unsigned i = 0; i != count; ++i )
                result.filename_offsets[base_idx + i] = arena_pos + listing.m_FilenameOffsets[i];
            arena_pos += static_cast<uint32_t>(listing.m_FilenameArena.size());
        }
        else {
            for( unsigned i = 0; i != count; ++i )
                result.filenames.emplace_back(listing.Filename(i));
        }

        std::memcpy(result.unix_modes.data() + base_idx,
                    listing.m_UnixModes.data(),
                    static_cast<size_t>(count) * sizeof(mode_t));
        std::memcpy(result.unix_types.data() + base_idx,
                    listing.m_UnixTypes.data(),
                    static_cast<size_t>(count) * sizeof(uint8_t));

        if( result.hosts.mode() == variable_container<>::type::dense ) {
            auto host_span = result.hosts.dense_values().subspan(base_idx, count);
            if( listing.HasCommonHost() )
                std::ranges::fill(host_span, listing.Host());
            else
                for( unsigned i = 0; i != count; ++i )
                    host_span[i] = listing.Host(i);
        }

        if( listing.HasCommonDirectory() ) {
            const uint32_t dir_id = intern_dir(listing.Directory());
            std::fill_n(result.directory_indices.data() + base_idx, count, dir_id);
        }
        else if( !listing.m_DirectoryTable.empty() ) {
            dir_remap.resize(listing.m_DirectoryTable.size());
            for( size_t t = 0; t != listing.m_DirectoryTable.size(); ++t )
                dir_remap[t] = intern_dir(listing.m_DirectoryTable[t]);
            for( unsigned i = 0; i != count; ++i )
                result.directory_indices[base_idx + i] = dir_remap[listing.m_DirectoryIndices[i]];
        }
        else {
            for( unsigned i = 0; i != count; ++i )
                result.directory_indices[base_idx + i] = intern_dir(listing.Directory(i));
        }

        copy_scalar_col(result.sizes, listing.m_Sizes, base_idx, count);
        copy_scalar_col(result.inodes, listing.m_Inodes, base_idx, count);
        copy_time_col(result.atimes, listing.m_ATimes, base_idx, count);
        copy_time_col(result.mtimes, listing.m_MTimes, base_idx, count);
        copy_time_col(result.ctimes, listing.m_CTimes, base_idx, count);
        copy_time_col(result.btimes, listing.m_BTimes, base_idx, count);
        copy_time_col(result.add_times, listing.m_AddTimes, base_idx, count);
        copy_scalar_col(result.uids, listing.m_UIDS, base_idx, count);
        copy_scalar_col(result.gids, listing.m_GIDS, base_idx, count);
        copy_scalar_col(result.unix_flags, listing.m_UnixFlags, base_idx, count);

        if( !listing.m_DisplayFilenames.empty() ) {
            for( unsigned i = 0; i != count; ++i )
                if( listing.m_DisplayFilenames.has(i) )
                    result.display_filenames.insert(base_idx + i, listing.m_DisplayFilenames[i]);
        }
        if( !listing.m_Symlinks.empty() ) {
            for( unsigned i = 0; i != count; ++i )
                if( listing.m_Symlinks.has(i) )
                    result.symlinks.insert(base_idx + i, listing.m_Symlinks[i]);
        }
        if( !listing.m_Tags.empty() ) {
            for( const auto &[idx, tags] : listing.m_Tags )
                if( idx < count )
                    result.tags.emplace(base_idx + idx, tags);
        }
        if( any_no_xattrs && !listing.m_NoXAttrs.empty() ) {
            for( unsigned i = 0; i != count; ++i )
                if( ((listing.m_NoXAttrs[i >> 3] >> (i & 7u)) & 1u) != 0 )
                    result.SetNoXAttrs(base_idx + i, true);
        }

        base_idx += count;
    }
    if( use_arena )
        result.filename_offsets[total_items] = arena_pos;

    return result;
}

ListingInput Listing::Compose(const std::vector<base::intrusive_ptr<const Listing>> &_listings,
                              const std::vector<std::vector<unsigned>> &_items_indeces)
{
    if( _listings.size() != _items_indeces.size() )
        throw std::invalid_argument("VFSListing::Compose input containers has different sizes");

    size_t total_items = 0;
    size_t total_arena_bytes = 0;
    bool all_have_size = true;
    bool all_have_inode = true;
    bool all_have_atime = true;
    bool all_have_mtime = true;
    bool all_have_ctime = true;
    bool all_have_btime = true;
    bool all_have_add_time = true;
    bool all_have_uid = true;
    bool all_have_gid = true;
    bool all_have_unix_flags = true;
    bool any_no_xattrs = false;
    VFSHostPtr common_host;
    bool host_is_common = true;

    for( size_t li = 0, le = _listings.size(); li != le; ++li ) {
        const Listing &listing = *_listings[li];
        const auto &indeces = _items_indeces[li];
        const unsigned lcount = listing.Count();
        if( indeces.empty() )
            continue;
        total_items += indeces.size();
        if( !listing.m_NoXAttrs.empty() )
            any_no_xattrs = true;
        if( host_is_common && listing.HasCommonHost() ) {
            const VFSHostPtr &h = listing.Host();
            if( common_host == nullptr )
                common_host = h;
            else if( common_host != h )
                host_is_common = false;
        }
        for( const unsigned i : indeces ) {
            if( i >= lcount )
                throw std::invalid_argument("VFSListing::Compose: invalid index");
            total_arena_bytes += static_cast<size_t>(listing.m_FilenameOffsets[i + 1] - listing.m_FilenameOffsets[i]);
            if( all_have_size && !listing.m_Sizes.has(i) )
                all_have_size = false;
            if( all_have_inode && !listing.m_Inodes.has(i) )
                all_have_inode = false;
            if( all_have_atime && !listing.m_ATimes.has(i) )
                all_have_atime = false;
            if( all_have_mtime && !listing.m_MTimes.has(i) )
                all_have_mtime = false;
            if( all_have_ctime && !listing.m_CTimes.has(i) )
                all_have_ctime = false;
            if( all_have_btime && !listing.m_BTimes.has(i) )
                all_have_btime = false;
            if( all_have_add_time && !listing.m_AddTimes.has(i) )
                all_have_add_time = false;
            if( all_have_uid && !listing.m_UIDS.has(i) )
                all_have_uid = false;
            if( all_have_gid && !listing.m_GIDS.has(i) )
                all_have_gid = false;
            if( all_have_unix_flags && !listing.m_UnixFlags.has(i) )
                all_have_unix_flags = false;
            if( host_is_common && !listing.HasCommonHost() ) {
                const VFSHostPtr &h = listing.Host(i);
                if( common_host == nullptr )
                    common_host = h;
                else if( common_host != h )
                    host_is_common = false;
            }
        }
    }

    ListingInput result;
    result.display_filenames.reset(variable_container<>::type::sparse);
    result.symlinks.reset(variable_container<>::type::sparse);

    if( total_items == 0 ) {
        result.hosts.reset(variable_container<>::type::dense);
        result.directories.reset(variable_container<>::type::dense);
        result.sizes.reset(variable_container<>::type::sparse);
        result.inodes.reset(variable_container<>::type::sparse);
        result.atimes.reset(variable_container<>::type::sparse);
        result.mtimes.reset(variable_container<>::type::sparse);
        result.ctimes.reset(variable_container<>::type::sparse);
        result.btimes.reset(variable_container<>::type::sparse);
        result.add_times.reset(variable_container<>::type::sparse);
        result.uids.reset(variable_container<>::type::sparse);
        result.gids.reset(variable_container<>::type::sparse);
        result.unix_flags.reset(variable_container<>::type::sparse);
        return result;
    }

    if( host_is_common && common_host != nullptr ) {
        result.hosts = variable_container<VFSHostPtr>{common_host};
    }
    else {
        result.hosts.reset(variable_container<>::type::dense);
        result.hosts.resize(total_items);
    }

    const bool use_arena = total_arena_bytes <= std::numeric_limits<uint32_t>::max();
    if( use_arena ) {
        result.filename_arena.resize(total_arena_bytes);
        result.filename_offsets.resize(total_items + 1);
    }
    else {
        result.filenames.reserve(total_items);
    }
    result.directory_indices.resize(total_items);
    result.unix_modes.resize(total_items);
    result.unix_types.resize(total_items);

    const auto init_col = [&](auto &_col, const bool _dense) {
        if( _dense ) {
            _col.reset(variable_container<>::type::dense);
            _col.resize(total_items);
        }
        else {
            _col.reset(variable_container<>::type::sparse);
        }
    };
    init_col(result.sizes, all_have_size);
    init_col(result.inodes, all_have_inode);
    init_col(result.atimes, all_have_atime);
    init_col(result.mtimes, all_have_mtime);
    init_col(result.ctimes, all_have_ctime);
    init_col(result.btimes, all_have_btime);
    init_col(result.add_times, all_have_add_time);
    init_col(result.uids, all_have_uid);
    init_col(result.gids, all_have_gid);
    init_col(result.unix_flags, all_have_unix_flags);
    if( any_no_xattrs )
        result.ResizeNoXAttrs(total_items);

    ankerl::unordered_dense::map<std::string, uint32_t, UnorderedStringHashEqual, UnorderedStringHashEqual> dir_to_id;
    const auto intern_dir = [&](const std::string &_dir) -> uint32_t {
        if( const auto it = dir_to_id.find(_dir); it != dir_to_id.end() )
            return it->second;
        const auto id = static_cast<uint32_t>(result.directory_table.size());
        result.directory_table.push_back(_dir);
        dir_to_id.emplace(_dir, id);
        return id;
    };

    const auto hosts_dense = result.hosts.mode() == variable_container<>::type::dense;
    const auto sizes_span = all_have_size ? result.sizes.dense_values() : std::span<uint64_t>{};
    const auto inodes_span = all_have_inode ? result.inodes.dense_values() : std::span<uint64_t>{};
    const auto atimes_span = all_have_atime ? result.atimes.dense_values() : std::span<time_t>{};
    const auto mtimes_span = all_have_mtime ? result.mtimes.dense_values() : std::span<time_t>{};
    const auto ctimes_span = all_have_ctime ? result.ctimes.dense_values() : std::span<time_t>{};
    const auto btimes_span = all_have_btime ? result.btimes.dense_values() : std::span<time_t>{};
    const auto add_times_span = all_have_add_time ? result.add_times.dense_values() : std::span<time_t>{};
    const auto uids_span = all_have_uid ? result.uids.dense_values() : std::span<uid_t>{};
    const auto gids_span = all_have_gid ? result.gids.dense_values() : std::span<gid_t>{};
    const auto flags_span = all_have_unix_flags ? result.unix_flags.dense_values() : std::span<uint32_t>{};

    size_t dst = 0;
    uint32_t arena_pos = 0;
    for( size_t li = 0, le = _listings.size(); li != le; ++li ) {
        const Listing &listing = *_listings[li];
        const auto &indeces = _items_indeces[li];
        if( indeces.empty() )
            continue;
        const bool common_dir = listing.HasCommonDirectory();
        const uint32_t common_dir_id = common_dir ? intern_dir(listing.Directory()) : 0;
        const bool has_disp = !listing.m_DisplayFilenames.empty();
        const bool has_sym = !listing.m_Symlinks.empty();
        const bool has_tags = !listing.m_Tags.empty();
        const bool has_nx = any_no_xattrs && !listing.m_NoXAttrs.empty();

        for( const unsigned i : indeces ) {
            if( use_arena ) {
                const uint32_t b = listing.m_FilenameOffsets[i];
                const uint32_t e = listing.m_FilenameOffsets[i + 1];
                const uint32_t len = e - b;
                result.filename_offsets[dst] = arena_pos;
                std::memcpy(result.filename_arena.data() + arena_pos, listing.m_FilenameArena.data() + b, len);
                arena_pos += len;
            }
            else {
                result.filenames.emplace_back(listing.Filename(i));
            }
            result.unix_modes[dst] = listing.m_UnixModes[i];
            result.unix_types[dst] = listing.m_UnixTypes[i];
            if( hosts_dense )
                result.hosts[dst] = listing.Host(i);
            result.directory_indices[dst] = common_dir ? common_dir_id : intern_dir(listing.Directory(i));

            if( all_have_size )
                sizes_span[dst] = listing.m_Sizes[i];
            else if( listing.m_Sizes.has(i) )
                result.sizes.insert(dst, listing.m_Sizes[i]);

            if( all_have_inode )
                inodes_span[dst] = listing.m_Inodes[i];
            else if( listing.m_Inodes.has(i) )
                result.inodes.insert(dst, listing.m_Inodes[i]);

            if( all_have_atime )
                atimes_span[dst] = listing.m_ATimes.at(i);
            else if( listing.m_ATimes.has(i) )
                result.atimes.insert(dst, listing.m_ATimes.at(i));

            if( all_have_btime )
                btimes_span[dst] = listing.m_BTimes.at(i);
            else if( listing.m_BTimes.has(i) )
                result.btimes.insert(dst, listing.m_BTimes.at(i));

            if( all_have_ctime )
                ctimes_span[dst] = listing.m_CTimes.at(i);
            else if( listing.m_CTimes.has(i) )
                result.ctimes.insert(dst, listing.m_CTimes.at(i));

            if( all_have_mtime )
                mtimes_span[dst] = listing.m_MTimes.at(i);
            else if( listing.m_MTimes.has(i) )
                result.mtimes.insert(dst, listing.m_MTimes.at(i));

            if( all_have_add_time )
                add_times_span[dst] = listing.m_AddTimes.at(i);
            else if( listing.m_AddTimes.has(i) )
                result.add_times.insert(dst, listing.m_AddTimes.at(i));

            if( all_have_uid )
                uids_span[dst] = listing.m_UIDS[i];
            else if( listing.m_UIDS.has(i) )
                result.uids.insert(dst, listing.m_UIDS[i]);

            if( all_have_gid )
                gids_span[dst] = listing.m_GIDS[i];
            else if( listing.m_GIDS.has(i) )
                result.gids.insert(dst, listing.m_GIDS[i]);

            if( all_have_unix_flags )
                flags_span[dst] = listing.m_UnixFlags[i];
            else if( listing.m_UnixFlags.has(i) )
                result.unix_flags.insert(dst, listing.m_UnixFlags[i]);

            if( has_disp && listing.m_DisplayFilenames.has(i) )
                result.display_filenames.insert(dst, listing.m_DisplayFilenames[i]);
            if( has_sym && listing.m_Symlinks.has(i) )
                result.symlinks.insert(dst, listing.m_Symlinks[i]);
            if( has_tags ) {
                if( const auto it = listing.m_Tags.find(i); it != listing.m_Tags.end() )
                    result.tags.emplace(dst, it->second);
            }
            if( has_nx && ((listing.m_NoXAttrs[i >> 3] >> (i & 7u)) & 1u) != 0 )
                result.SetNoXAttrs(dst, true);

            ++dst;
        }
    }
    if( use_arena )
        result.filename_offsets[total_items] = arena_pos;

    return result;
}

VFSListingPtr Listing::ProduceUpdatedTemporaryPanelListing(const Listing &_original, VFSCancelChecker _cancel_checker)
{
    return ProduceUpdatedTemporaryPanelListing(_original, std::move(_cancel_checker), {});
}

VFSListingPtr Listing::ProduceUpdatedTemporaryPanelListing(
    const Listing &_original,
    VFSCancelChecker _cancel_checker,
    const std::function<std::optional<std::string>(unsigned)> &_renamed_filename)
{
    const unsigned orig_count = _original.Count();
    if( _cancel_checker && _cancel_checker() )
        return nullptr;

    if( orig_count == 0 ) {
        ListingInput empty;
        empty.title = _original.Title();
        empty.hosts.reset(variable_container<>::type::dense);
        empty.directories.reset(variable_container<>::type::dense);
        return Build(std::move(empty));
    }

    // Evaluate user callback on the calling thread first so non-thread-safe callbacks stay safe.
    std::vector<std::optional<std::string>> renamed_candidates;
    if( _renamed_filename ) {
        renamed_candidates.resize(orig_count);
        for( unsigned i = 0; i != orig_count; ++i ) {
            if( _cancel_checker && _cancel_checker() )
                return nullptr;
            renamed_candidates[i] = _renamed_filename(i);
        }
    }

    struct StatOutcome {
        VFSStat st;
        bool valid = false;
        bool was_renamed = false;
    };
    std::vector<StatOutcome> outcomes(orig_count);

    auto stat_item = [&](const unsigned _i, std::string &_path_buf) {
        const uint64_t stat_flags = _original.IsSymlink(_i) ? VFSFlags::F_NoFollow : 0;
        const std::string &dir = _original.Directory(_i);
        const VFSHostPtr &host = _original.Host(_i);

        std::expected<VFSStat, Error> st = std::unexpected(Error{Error::POSIX, ENOENT});
        bool was_renamed = false;
        if( !renamed_candidates.empty() && renamed_candidates[_i] && !renamed_candidates[_i]->empty() ) {
            _path_buf.assign(dir);
            _path_buf.append(*renamed_candidates[_i]);
            st = host->Stat(_path_buf, stat_flags, _cancel_checker);
            if( st )
                was_renamed = true;
        }
        if( !st ) {
            _path_buf.assign(dir);
            _path_buf.append(_original.Filename(_i));
            st = host->Stat(_path_buf, stat_flags, _cancel_checker);
        }
        if( st ) {
            outcomes[_i].st = *st;
            outcomes[_i].valid = true;
            outcomes[_i].was_renamed = was_renamed;
        }
    };

    // Identify native items eligible for bounded-parallel Stat(); keep non-native items sequential.
    constexpr unsigned kParallelThreshold = 32;
    const bool all_native = _original.HasCommonHost() && _original.Host()->IsNativeFS();
    std::vector<unsigned> native_indices;
    std::vector<unsigned> other_indices;
    if( !all_native ) {
        native_indices.reserve(orig_count);
        for( unsigned i = 0; i != orig_count; ++i ) {
            if( _original.Host(i)->IsNativeFS() )
                native_indices.push_back(i);
            else
                other_indices.push_back(i);
        }
    }

    const size_t native_count = all_native ? static_cast<size_t>(orig_count) : native_indices.size();
    const unsigned worker_count = std::min<unsigned>(8u, std::max<unsigned>(1u, std::thread::hardware_concurrency()));
    if( native_count >= kParallelThreshold && worker_count > 1 ) {
        const unsigned threads = std::min<unsigned>(worker_count, static_cast<unsigned>(native_count));
        const size_t chunk = (native_count + threads - 1) / threads;
        const nc::base::DispatchGroup group{nc::base::DispatchGroup::High};
        for( unsigned t = 0; t != threads; ++t ) {
            const size_t begin = static_cast<size_t>(t) * chunk;
            const size_t end = std::min(native_count, begin + chunk);
            if( begin >= end )
                break;
            group.Run([&, begin, end] {
                std::string path_buf;
                path_buf.reserve(256);
                for( size_t k = begin; k != end; ++k ) {
                    if( _cancel_checker && _cancel_checker() )
                        return;
                    const unsigned idx = all_native ? static_cast<unsigned>(k) : native_indices[k];
                    stat_item(idx, path_buf);
                }
            });
        }
        group.Wait();
    }
    else {
        std::string path_buf;
        path_buf.reserve(256);
        for( size_t k = 0; k != native_count; ++k ) {
            if( _cancel_checker && _cancel_checker() )
                return nullptr;
            const unsigned idx = all_native ? static_cast<unsigned>(k) : native_indices[k];
            stat_item(idx, path_buf);
        }
    }

    if( !other_indices.empty() ) {
        std::string path_buf;
        path_buf.reserve(256);
        for( const unsigned idx : other_indices ) {
            if( _cancel_checker && _cancel_checker() )
                return nullptr;
            stat_item(idx, path_buf);
        }
    }

    if( _cancel_checker && _cancel_checker() )
        return nullptr;

    size_t valid_count = 0;
    size_t total_arena_bytes = 0;
    bool all_size = true;
    bool all_inode = true;
    bool all_atime = true;
    bool all_btime = true;
    bool all_ctime = true;
    bool all_mtime = true;
    bool all_uid = true;
    bool all_gid = true;
    bool all_flags = true;
    VFSHostPtr common_host;
    bool host_is_common = true;

    for( unsigned i = 0; i != orig_count; ++i ) {
        if( !outcomes[i].valid )
            continue;
        ++valid_count;
        const std::string_view fn =
            outcomes[i].was_renamed ? std::string_view{*renamed_candidates[i]} : _original.Filename(i);
        total_arena_bytes += fn.size() + 1;
        const auto &m = outcomes[i].st.meaning;
        if( !m.size )
            all_size = false;
        if( !m.inode )
            all_inode = false;
        if( !m.atime )
            all_atime = false;
        if( !m.btime )
            all_btime = false;
        if( !m.ctime )
            all_ctime = false;
        if( !m.mtime )
            all_mtime = false;
        if( !m.uid )
            all_uid = false;
        if( !m.gid )
            all_gid = false;
        if( !m.flags )
            all_flags = false;
        if( host_is_common ) {
            const VFSHostPtr &h = _original.Host(i);
            if( common_host == nullptr )
                common_host = h;
            else if( common_host != h )
                host_is_common = false;
        }
    }

    ListingInput result;
    result.title = _original.Title();
    result.display_filenames.reset(variable_container<>::type::sparse);
    result.symlinks.reset(variable_container<>::type::sparse);
    result.add_times.reset(variable_container<>::type::sparse);

    if( valid_count == 0 ) {
        result.hosts.reset(variable_container<>::type::dense);
        result.directories.reset(variable_container<>::type::dense);
        result.sizes.reset(variable_container<>::type::sparse);
        result.inodes.reset(variable_container<>::type::sparse);
        result.atimes.reset(variable_container<>::type::sparse);
        result.mtimes.reset(variable_container<>::type::sparse);
        result.ctimes.reset(variable_container<>::type::sparse);
        result.btimes.reset(variable_container<>::type::sparse);
        result.uids.reset(variable_container<>::type::sparse);
        result.gids.reset(variable_container<>::type::sparse);
        result.unix_flags.reset(variable_container<>::type::sparse);
        return Build(std::move(result));
    }

    if( host_is_common && common_host != nullptr ) {
        result.hosts = variable_container<VFSHostPtr>{common_host};
    }
    else {
        result.hosts.reset(variable_container<>::type::dense);
        result.hosts.resize(valid_count);
    }

    const bool use_arena = total_arena_bytes <= std::numeric_limits<uint32_t>::max();
    if( use_arena ) {
        result.filename_arena.resize(total_arena_bytes);
        result.filename_offsets.resize(valid_count + 1);
    }
    else {
        result.filenames.reserve(valid_count);
    }
    result.directory_indices.resize(valid_count);
    result.unix_modes.resize(valid_count);
    result.unix_types.resize(valid_count);

    const auto init_col = [&](auto &_col, const bool _dense) {
        if( _dense ) {
            _col.reset(variable_container<>::type::dense);
            _col.resize(valid_count);
        }
        else {
            _col.reset(variable_container<>::type::sparse);
        }
    };
    init_col(result.sizes, all_size);
    init_col(result.inodes, all_inode);
    init_col(result.atimes, all_atime);
    init_col(result.btimes, all_btime);
    init_col(result.ctimes, all_ctime);
    init_col(result.mtimes, all_mtime);
    init_col(result.uids, all_uid);
    init_col(result.gids, all_gid);
    init_col(result.unix_flags, all_flags);

    ankerl::unordered_dense::map<std::string, uint32_t, UnorderedStringHashEqual, UnorderedStringHashEqual> dir_to_id;
    const auto intern_dir = [&](const std::string &_dir) -> uint32_t {
        if( const auto it = dir_to_id.find(_dir); it != dir_to_id.end() )
            return it->second;
        const auto id = static_cast<uint32_t>(result.directory_table.size());
        result.directory_table.push_back(_dir);
        dir_to_id.emplace(_dir, id);
        return id;
    };

    const bool hosts_dense = result.hosts.mode() == variable_container<>::type::dense;
    const auto sizes_span = all_size ? result.sizes.dense_values() : std::span<uint64_t>{};
    const auto inodes_span = all_inode ? result.inodes.dense_values() : std::span<uint64_t>{};
    const auto atimes_span = all_atime ? result.atimes.dense_values() : std::span<time_t>{};
    const auto btimes_span = all_btime ? result.btimes.dense_values() : std::span<time_t>{};
    const auto ctimes_span = all_ctime ? result.ctimes.dense_values() : std::span<time_t>{};
    const auto mtimes_span = all_mtime ? result.mtimes.dense_values() : std::span<time_t>{};
    const auto uids_span = all_uid ? result.uids.dense_values() : std::span<uid_t>{};
    const auto gids_span = all_gid ? result.gids.dense_values() : std::span<gid_t>{};
    const auto flags_span = all_flags ? result.unix_flags.dense_values() : std::span<uint32_t>{};

    size_t dst = 0;
    uint32_t arena_pos = 0;
    for( unsigned i = 0; i != orig_count; ++i ) {
        if( !outcomes[i].valid )
            continue;
        const VFSStat &st = outcomes[i].st;
        const std::string_view fn =
            outcomes[i].was_renamed ? std::string_view{*renamed_candidates[i]} : _original.Filename(i);
        if( use_arena ) {
            result.filename_offsets[dst] = arena_pos;
            std::memcpy(result.filename_arena.data() + arena_pos, fn.data(), fn.size());
            result.filename_arena[arena_pos + fn.size()] = '\0';
            arena_pos += static_cast<uint32_t>(fn.size() + 1);
        }
        else {
            result.filenames.emplace_back(fn);
        }
        result.unix_modes[dst] = _original.UnixMode(i);
        result.unix_types[dst] = _original.UnixType(i);
        if( hosts_dense )
            result.hosts[dst] = _original.Host(i);
        result.directory_indices[dst] = intern_dir(_original.Directory(i));

        if( all_size )
            sizes_span[dst] = st.size;
        else if( st.meaning.size )
            result.sizes.insert(dst, st.size);

        if( all_inode )
            inodes_span[dst] = st.inode;
        else if( st.meaning.inode )
            result.inodes.insert(dst, st.inode);

        if( all_atime )
            atimes_span[dst] = st.atime.tv_sec;
        else if( st.meaning.atime )
            result.atimes.insert(dst, st.atime.tv_sec);

        if( all_btime )
            btimes_span[dst] = st.btime.tv_sec;
        else if( st.meaning.btime )
            result.btimes.insert(dst, st.btime.tv_sec);

        if( all_ctime )
            ctimes_span[dst] = st.ctime.tv_sec;
        else if( st.meaning.ctime )
            result.ctimes.insert(dst, st.ctime.tv_sec);

        if( all_mtime )
            mtimes_span[dst] = st.mtime.tv_sec;
        else if( st.meaning.mtime )
            result.mtimes.insert(dst, st.mtime.tv_sec);

        if( all_uid )
            uids_span[dst] = st.uid;
        else if( st.meaning.uid )
            result.uids.insert(dst, st.uid);

        if( all_gid )
            gids_span[dst] = st.gid;
        else if( st.meaning.gid )
            result.gids.insert(dst, st.gid);

        if( all_flags )
            flags_span[dst] = st.flags;
        else if( st.meaning.flags )
            result.unix_flags.insert(dst, st.flags);

        if( _original.HasSymlink(i) )
            result.symlinks.insert(dst, _original.Symlink(i));
        if( !outcomes[i].was_renamed && _original.HasDisplayFilename(i) )
            result.display_filenames.insert(dst, _original.m_DisplayFilenames[i]);

        ++dst;
    }
    if( use_arena )
        result.filename_offsets[valid_count] = arena_pos;

    return Build(std::move(result));
}

const base::intrusive_ptr<const Listing> &Listing::EmptyListing() noexcept
{
    [[clang::no_destroy]] static const base::intrusive_ptr<const Listing> empty = [] {
        auto l = base::intrusive_ptr{new Listing};
        l->m_ItemsCount = 0;
        l->m_Hosts.insert(0, Host::DummyHost());
        l->m_Directories.insert(0, "/");
        return l;
    }();
    return empty;
}

void Listing::BuildFilenames()
{
    size_t i = 0;
    const size_t e = m_ItemsCount;

    m_FilenamesCF = std::make_unique<std::atomic<CFStringRef>[]>(e);
    for( size_t n = 0; n != e; ++n )
        m_FilenamesCF[n].store(nullptr, std::memory_order_relaxed);
    m_ExtensionOffsets = std::make_unique<uint16_t[]>(e);
    m_DisplayFilenamesCF = variable_container<base::CFString>(variable_container<>::type::sparse);

    for( ; i != e; ++i ) {
        const std::string_view current = Filename(static_cast<unsigned>(i));

        // NB: the filenames are not bridged into CFStrings here - that happens lazily in
        // FilenameCF(), see the comment in the header. Display names are few, so they are built
        // eagerly.
        if( m_DisplayFilenames.has(static_cast<unsigned>(i)) )
            m_DisplayFilenamesCF.insert(static_cast<unsigned>(i),
                                        UTF8WithFallback(m_DisplayFilenames[static_cast<unsigned>(i)]));

        // parse extension if any
        // here we skip possible cases like
        // filename. and .filename
        // in such cases we think there's no extension at all
        uint16_t offset = 0;
        const auto dot_it = current.find_last_of('.');
        if( dot_it != std::string_view::npos && dot_it != 0 && dot_it != current.size() - 1 )
            offset = uint16_t(dot_it + 1);
        m_ExtensionOffsets[i] = offset;
    }
}

std::chrono::nanoseconds Listing::BuildTicksTimestamp() const noexcept
{
    return m_CreationTicks;
}

#define VFS_LISTING_CHECK_BOUNDS(a)                                                                                    \
    if( (a) >= m_ItemsCount ) [[unlikely]]                                                                             \
        throw std::out_of_range(std::string(__PRETTY_FUNCTION__) + ": index out of range");

bool Listing::HasExtension(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_ExtensionOffsets[_ind] != 0;
}

uint16_t Listing::ExtensionOffset(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_ExtensionOffsets[_ind];
}

const char *Listing::Extension(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_FilenameArena.data() + m_FilenameOffsets[_ind] + m_ExtensionOffsets[_ind];
}

std::string_view Listing::Filename(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    const uint32_t begin = m_FilenameOffsets[_ind];
    const uint32_t end = m_FilenameOffsets[_ind + 1];
    assert(end > begin);
    return {m_FilenameArena.data() + begin, static_cast<size_t>(end - begin - 1)};
}

const char *Listing::FilenameC(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_FilenameArena.data() + m_FilenameOffsets[_ind];
}

CFStringRef Listing::FilenameCF(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    if( const CFStringRef cached = m_FilenamesCF[_ind].load(std::memory_order_acquire); cached != nullptr )
        return cached;
    return MaterializeFilenameCF(_ind);
}

CFStringRef Listing::MaterializeFilenameCF(unsigned _ind) const
{
    // if the filename is badly broken and UTF8 is invalid - treat it like MacRoman encoding
    const base::CFString created = UTF8WithFallback(Filename(_ind));
    if( !created )
        return nullptr;
    const CFStringRef raw = *created;
    CFRetain(raw); // candidate reference owned by m_FilenamesCF[_ind]
    CFStringRef expected = nullptr;
    if( m_FilenamesCF[_ind].compare_exchange_strong(
            expected, raw, std::memory_order_release, std::memory_order_acquire) ) {
        return raw;
    }
    CFRelease(raw);
    return expected;
}

std::string Listing::Path(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    const std::string &dir = Directory(_ind);
    if( !IsDotDot(_ind) ) {
        const std::string_view name = Filename(_ind);
        std::string p;
        p.reserve(dir.size() + name.size());
        p.append(dir);
        p.append(name);
        return p;
    }
    else {
        std::string p = dir;
        if( p.length() > 1 )
            p.pop_back();
        return p;
    }
}

std::string Listing::FilenameWithoutExt(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    const std::string_view name = Filename(_ind);
    if( m_ExtensionOffsets[_ind] == 0 )
        return std::string(name);
    return std::string(name.substr(0, m_ExtensionOffsets[_ind] - 1));
}

const VFSHostPtr &Listing::Host() const
{
    if( HasCommonHost() )
        return m_Hosts[0];
    throw std::logic_error("Listing::Host() called for listing with no common host");
}

const VFSHostPtr &Listing::Host(unsigned _ind) const
{
    if( HasCommonHost() )
        return m_Hosts[0];
    else {
        VFS_LISTING_CHECK_BOUNDS(_ind);
        return m_Hosts[_ind];
    }
}

const std::string &Listing::Directory() const
{
    if( HasCommonDirectory() )
        return m_Directories[0];
    throw std::logic_error("Listing::Directory() called for listing with no common directory");
}

const std::string &Listing::Directory(unsigned _ind) const
{
    if( HasCommonDirectory() ) {
        return m_Directories[0];
    }
    VFS_LISTING_CHECK_BOUNDS(_ind);
    if( !m_DirectoryTable.empty() )
        return m_DirectoryTable[m_DirectoryIndices[_ind]];
    return m_Directories[_ind];
}

unsigned Listing::Count() const noexcept
{
    return m_ItemsCount;
};

bool Listing::Empty() const noexcept
{
    return m_ItemsCount == 0;
}

bool Listing::IsUniform() const noexcept
{
    return HasCommonHost() && HasCommonDirectory();
}

const std::string &Listing::Title() const noexcept
{
    return m_Title;
}

bool Listing::HasCommonHost() const noexcept
{
    return m_Hosts.mode() == base::variable_container<>::type::common;
}

bool Listing::HasCommonDirectory() const noexcept
{
    return m_DirectoryTable.empty() && m_Directories.mode() == base::variable_container<>::type::common;
}

bool Listing::HasSize(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_Sizes.has(_ind);
}

uint64_t Listing::Size(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_Sizes.has(_ind) ? m_Sizes[_ind] : 0;
}

bool Listing::HasInode(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_Inodes.has(_ind);
}

uint64_t Listing::Inode(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_Inodes.has(_ind) ? m_Inodes[_ind] : 0;
}

bool Listing::HasATime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_ATimes.has(_ind);
}

time_t Listing::ATime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_ATimes.has(_ind) ? m_ATimes.at(_ind) : m_CreationTime;
}

bool Listing::HasMTime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_MTimes.has(_ind);
}

time_t Listing::MTime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_MTimes.has(_ind) ? m_MTimes.at(_ind) : m_CreationTime;
}

bool Listing::HasCTime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_CTimes.has(_ind);
}

time_t Listing::CTime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_CTimes.has(_ind) ? m_CTimes.at(_ind) : m_CreationTime;
}

bool Listing::HasBTime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_BTimes.has(_ind);
}

time_t Listing::BTime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_BTimes.has(_ind) ? m_BTimes.at(_ind) : m_CreationTime;
}

bool Listing::HasAddTime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_AddTimes.has(_ind);
}

time_t Listing::AddTime(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_AddTimes.has(_ind) ? m_AddTimes.at(_ind) : BTime(_ind);
}

mode_t Listing::UnixMode(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_UnixModes[_ind];
}

uint8_t Listing::UnixType(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_UnixTypes[_ind];
}

bool Listing::HasUID(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_UIDS.has(_ind);
}

uid_t Listing::UID(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_UIDS.has(_ind) ? m_UIDS[_ind] : 0;
}

bool Listing::HasGID(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_GIDS.has(_ind);
}

gid_t Listing::GID(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_GIDS.has(_ind) ? m_GIDS[_ind] : 0;
}

bool Listing::HasUnixFlags(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_UnixFlags.has(_ind);
}

uint32_t Listing::UnixFlags(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_UnixFlags.has(_ind) ? m_UnixFlags[_ind] : 0;
}

bool Listing::HasSymlink(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_Symlinks.has(_ind);
}

const std::string &Listing::Symlink(unsigned _ind) const
{
    [[clang::no_destroy]] static const std::string st;
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_Symlinks.has(_ind) ? m_Symlinks[_ind] : st;
}

bool Listing::HasTags(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_Tags.contains(_ind);
}

std::span<const utility::Tags::Tag> Listing::Tags(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    if( const auto it = m_Tags.find(_ind); it != m_Tags.end() )
        return it->second;
    return {};
}

bool Listing::HasNoXAttrs(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    const size_t byte_idx = static_cast<size_t>(_ind) >> 3;
    if( byte_idx >= m_NoXAttrs.size() )
        return false;
    return ((m_NoXAttrs[byte_idx] >> (_ind & 7u)) & 1u) != 0;
}

bool Listing::HasDisplayFilename(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_DisplayFilenames.has(_ind);
}

size_t Listing::ApproximateMemoryFootprint() const noexcept
{
    using nc::base::variable_container;
    const auto container_bytes = [](const auto &_c, const size_t _element_size) -> size_t {
        switch( _c.mode() ) {
            case variable_container<>::type::dense:
                // the capacity is what actually sits in memory
                return std::max(_c.dense_values().size(), _c.capacity()) * _element_size;
            case variable_container<>::type::sparse:
                return _c.size() * (_element_size + 32); // a rough per-node overhead of the map
            case variable_container<>::type::common:
                return _element_size;
        }
        return 0;
    };

    size_t total = sizeof(Listing);
    total += m_Title.capacity();
    total += m_FilenameArena.capacity();
    total += m_FilenameOffsets.capacity() * sizeof(uint32_t);
    total += m_FilenamesCF ? static_cast<size_t>(m_ItemsCount) * sizeof(std::atomic<CFStringRef>) : 0;
    total += m_ExtensionOffsets ? static_cast<size_t>(m_ItemsCount) * sizeof(uint16_t) : 0;
    total += m_UnixModes.capacity() * sizeof(mode_t);
    total += m_UnixTypes.capacity() * sizeof(uint8_t);
    total += container_bytes(m_Hosts, sizeof(VFSHostPtr));
    total += container_bytes(m_Directories, sizeof(std::string));
    total += m_DirectoryTable.capacity() * sizeof(std::string);
    for( const auto &d : m_DirectoryTable )
        if( d.capacity() > sizeof(std::string) )
            total += d.capacity();
    total += m_DirectoryIndices.capacity() * sizeof(uint32_t);
    total += m_NoXAttrs.capacity();
    total += container_bytes(m_Sizes, sizeof(uint64_t));
    total += container_bytes(m_Inodes, sizeof(uint64_t));
    const auto time_bytes = [&](const TimeColumn &_col) {
        if( const auto *compact = std::get_if<TimeColumn::Compact>(&_col.storage) )
            return container_bytes(*compact, sizeof(int32_t));
        return container_bytes(std::get<TimeColumn::Wide>(_col.storage), sizeof(time_t));
    };
    total += time_bytes(m_ATimes);
    total += time_bytes(m_MTimes);
    total += time_bytes(m_CTimes);
    total += time_bytes(m_BTimes);
    total += time_bytes(m_AddTimes);
    total += container_bytes(m_UIDS, sizeof(uid_t));
    total += container_bytes(m_GIDS, sizeof(gid_t));
    total += container_bytes(m_UnixFlags, sizeof(uint32_t));
    total += container_bytes(m_Symlinks, sizeof(std::string));
    total += container_bytes(m_DisplayFilenames, sizeof(std::string));
    total += container_bytes(m_DisplayFilenamesCF, sizeof(base::CFString));
    return total;
}

bool Listing::HasAnyTimes() const noexcept
{
    return !m_ATimes.empty() || !m_MTimes.empty() || !m_CTimes.empty() || !m_BTimes.empty();
}

bool Listing::HasAnyDisplayFilenames() const noexcept
{
    return !m_DisplayFilenames.empty();
}

bool Listing::HasAnyAddTimes() const noexcept
{
    return !m_AddTimes.empty();
}

bool Listing::HasAnySymlinks() const noexcept
{
    return !m_Symlinks.empty();
}

bool Listing::HasAnyTags() const noexcept
{
    return !m_Tags.empty();
}

std::string_view Listing::DisplayFilename(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_DisplayFilenames.has(_ind) ? std::string_view{m_DisplayFilenames[_ind]} : Filename(_ind);
}

CFStringRef Listing::DisplayFilenameCF(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_DisplayFilenamesCF.has(_ind) ? *m_DisplayFilenamesCF[_ind] : FilenameCF(_ind);
}

bool Listing::IsDotDot(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    const std::string_view s = Filename(_ind);
    return s.size() == 2 && s[0] == '.' && s[1] == '.';
}

bool Listing::IsDir(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return (m_UnixModes[_ind] & m_S_IFMT) == m_S_IFDIR;
}

bool Listing::IsReg(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return (m_UnixModes[_ind] & m_S_IFMT) == m_S_IFREG;
}

bool Listing::IsSymlink(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return m_UnixTypes[_ind] == m_DT_LNK;
}

bool Listing::IsHidden(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return (Filename(_ind)[0] == '.' || (UnixFlags(_ind) & m_UF_HIDDEN)) && !IsDotDot(_ind);
}

ListingItem Listing::Item(unsigned _ind) const
{
    VFS_LISTING_CHECK_BOUNDS(_ind);
    return {base::intrusive_ptr{this}, _ind};
}

Listing::iterator Listing::begin() const noexcept
{
    iterator it;
    it.i = ListingItem(base::intrusive_ptr{this}, 0);
    return it;
}

Listing::iterator Listing::end() const noexcept
{
    iterator it;
    it.i = ListingItem(base::intrusive_ptr{this}, m_ItemsCount);
    return it;
}

#undef VFS_LISTING_CHECK_BOUNDS

ListingItem::ListingItem() noexcept : L(nullptr), I(std::numeric_limits<unsigned>::max())
{
}

ListingItem::ListingItem(const base::intrusive_ptr<const class Listing> &_listing, unsigned _ind) noexcept
    : L(_listing), I(_ind)
{
}

ListingItem::operator bool() const noexcept
{
    return static_cast<bool>(L);
}

const base::intrusive_ptr<const Listing> &ListingItem::Listing() const noexcept
{
    return L;
}

unsigned ListingItem::Index() const noexcept
{
    return I;
}

std::string ListingItem::Path() const
{
    return L->Path(I);
}

const VFSHostPtr &ListingItem::Host() const
{
    return L->Host(I);
}

const std::string &ListingItem::Directory() const
{
    return L->Directory(I);
}

std::string_view ListingItem::Filename() const
{
    return L->Filename(I);
}

const char *ListingItem::FilenameC() const
{
    return L->FilenameC(I);
}

size_t ListingItem::FilenameLen() const
{
    return L->Filename(I).length();
}

CFStringRef ListingItem::FilenameCF() const
{
    return L->FilenameCF(I);
}

bool ListingItem::HasDisplayName() const
{
    return L->HasDisplayFilename(I);
}

std::string_view ListingItem::DisplayName() const
{
    return L->DisplayFilename(I);
}

CFStringRef ListingItem::DisplayNameCF() const
{
    return L->DisplayFilenameCF(I);
}

bool ListingItem::HasExtension() const
{
    return L->HasExtension(I);
}

uint16_t ListingItem::ExtensionOffset() const
{
    return L->ExtensionOffset(I);
}

const char *ListingItem::Extension() const
{
    return L->Extension(I);
}

const char *ListingItem::ExtensionIfAny() const
{
    return HasExtension() ? Extension() : "";
}

std::string ListingItem::FilenameWithoutExt() const
{
    return L->FilenameWithoutExt(I);
}

mode_t ListingItem::UnixMode() const
{
    return L->UnixMode(I);
}

uint8_t ListingItem::UnixType() const
{
    return L->UnixType(I);
}

bool ListingItem::HasSize() const
{
    return L->HasSize(I);
}

uint64_t ListingItem::Size() const
{
    return L->Size(I);
}

bool ListingItem::HasInode() const
{
    return L->HasInode(I);
}

uint64_t ListingItem::Inode() const
{
    return L->Inode(I);
}

bool ListingItem::HasATime() const
{
    return L->HasATime(I);
}

time_t ListingItem::ATime() const
{
    return L->ATime(I);
}

bool ListingItem::HasMTime() const
{
    return L->HasMTime(I);
}

time_t ListingItem::MTime() const
{
    return L->MTime(I);
}

bool ListingItem::HasCTime() const
{
    return L->HasCTime(I);
}

time_t ListingItem::CTime() const
{
    return L->CTime(I);
}

bool ListingItem::HasBTime() const
{
    return L->HasBTime(I);
}

time_t ListingItem::BTime() const
{
    return L->BTime(I);
}

bool ListingItem::HasAddTime() const
{
    return L->HasAddTime(I);
}

time_t ListingItem::AddTime() const
{
    return L->AddTime(I);
}

bool ListingItem::HasUnixFlags() const
{
    return L->HasUnixFlags(I);
}

uint32_t ListingItem::UnixFlags() const
{
    return L->UnixFlags(I);
}

bool ListingItem::HasUnixUID() const
{
    return L->HasUID(I);
}

uid_t ListingItem::UnixUID() const
{
    return L->UID(I);
}

bool ListingItem::HasUnixGID() const
{
    return L->HasGID(I);
}

gid_t ListingItem::UnixGID() const
{
    return L->GID(I);
}

bool ListingItem::HasSymlink() const
{
    return L->HasSymlink(I);
}

const std::string &ListingItem::Symlink() const
{
    return L->Symlink(I);
}

bool ListingItem::HasTags() const
{
    return L->HasTags(I);
}

std::span<const utility::Tags::Tag> ListingItem::Tags() const
{
    return L->Tags(I);
}

bool ListingItem::HasNoXAttrs() const
{
    return L->HasNoXAttrs(I);
}

bool ListingItem::IsDir() const
{
    return L->IsDir(I);
}

bool ListingItem::IsReg() const
{
    return L->IsReg(I);
}

bool ListingItem::IsSymlink() const
{
    return L->IsSymlink(I);
}

bool ListingItem::IsDotDot() const
{
    return L->IsDotDot(I);
}

bool ListingItem::IsHidden() const
{
    return L->IsHidden(I);
}

bool ListingItem::operator==(const ListingItem &_) const noexcept
{
    return I == _.I && L == _.L;
}

bool ListingItem::operator!=(const ListingItem &_) const noexcept
{
    return I != _.I || L != _.L;
}

Listing::iterator &Listing::iterator::operator--() noexcept // prefix decrement
{
    i.I--;
    return *this;
}

Listing::iterator &Listing::iterator::operator++() noexcept // prefix increment
{
    i.I++;
    return *this;
}

Listing::iterator Listing::iterator::operator--(int) noexcept // posfix decrement
{
    auto p = *this;
    i.I--;
    return p;
}

Listing::iterator Listing::iterator::operator++(int) noexcept // posfix increment
{
    auto p = *this;
    i.I++;
    return p;
}

Listing::iterator Listing::iterator::operator+(long _diff) const noexcept
{
    auto p = *this;
    p.i.I += _diff;
    return p;
}

Listing::iterator Listing::iterator::operator-(long _diff) const noexcept
{
    auto p = *this;
    p.i.I -= _diff;
    return p;
}

long Listing::iterator::operator-(const iterator &_rhs) const noexcept
{
    return static_cast<long>(i.I) - static_cast<long>(_rhs.i.I);
}

Listing::iterator &Listing::iterator::operator+=(long _diff) noexcept
{
    i.I += _diff;
    return *this;
}

Listing::iterator &Listing::iterator::operator-=(long _diff) noexcept
{
    i.I -= _diff;
    return *this;
}

bool Listing::iterator::operator==(const iterator &_r) const noexcept
{
    return i.I == _r.i.I && i.L == _r.i.L;
}

bool Listing::iterator::operator!=(const iterator &_r) const noexcept
{
    return !(*this == _r);
}

bool Listing::iterator::operator<(const iterator &_r) const noexcept
{
    return i.I < _r.i.I;
}

bool Listing::iterator::operator<=(const iterator &_r) const noexcept
{
    return i.I <= _r.i.I;
}

bool Listing::iterator::operator>(const iterator &_r) const noexcept
{
    return i.I > _r.i.I;
}

bool Listing::iterator::operator>=(const iterator &_r) const noexcept
{
    return i.I >= _r.i.I;
}

const ListingItem &Listing::iterator::operator*() const noexcept
{
    return i;
}

ListingInput MakeListingInputRange(const ListingInput &_src, const size_t _begin, const size_t _end)
{
    assert(_begin <= _end);
    assert(_end <= _src.ItemCount());
    const size_t count = _end - _begin;

    ListingInput out;
    out.title = _src.title;

    const auto clone = [&](auto &_dst, const auto &_source) {
        using container_t = std::remove_cvref_t<decltype(_dst)>;
        using type_t = typename container_t::type;
        switch( _source.mode() ) {
            case type_t::common:
                _dst = _source;
                break;
            case type_t::dense: {
                _dst.reset(type_t::dense);
                _dst.resize(count);
                const std::span<const typename container_t::value_type> values = _source.dense_values();
                std::copy_n(values.begin() + _begin, count, _dst.dense_values().begin());
                break;
            }
            case type_t::sparse:
                _dst.reset(type_t::sparse);
                for( size_t i = _begin; i != _end; ++i )
                    if( _source.has(i) )
                        _dst.insert(i - _begin, _source[i]);
                break;
        }
    };

    clone(out.hosts, _src.hosts);
    if( _src.HasIndexedDirectories() ) {
        if( count == 0 ) {
            out.directories.reset(base::variable_container<>::type::dense);
        }
        else {
            std::vector<uint32_t> remap(_src.directory_table.size(), std::numeric_limits<uint32_t>::max());
            out.directory_indices.resize(count);
            for( size_t i = 0; i != count; ++i ) {
                const uint32_t src_id = _src.directory_indices[_begin + i];
                uint32_t dst_id = remap[src_id];
                if( dst_id == std::numeric_limits<uint32_t>::max() ) {
                    dst_id = static_cast<uint32_t>(out.directory_table.size());
                    out.directory_table.push_back(_src.directory_table[src_id]);
                    remap[src_id] = dst_id;
                }
                out.directory_indices[i] = dst_id;
            }
        }
    }
    else {
        clone(out.directories, _src.directories);
    }
    clone(out.display_filenames, _src.display_filenames);
    clone(out.sizes, _src.sizes);
    clone(out.inodes, _src.inodes);
    clone(out.atimes, _src.atimes);
    clone(out.mtimes, _src.mtimes);
    clone(out.ctimes, _src.ctimes);
    clone(out.btimes, _src.btimes);
    clone(out.add_times, _src.add_times);
    clone(out.uids, _src.uids);
    clone(out.gids, _src.gids);
    clone(out.unix_flags, _src.unix_flags);
    clone(out.symlinks, _src.symlinks);

    if( _src.HasFilenameArena() ) {
        const uint32_t arena_begin = _src.filename_offsets[_begin];
        const uint32_t arena_end = _src.filename_offsets[_end];
        out.filename_arena.assign(_src.filename_arena.begin() + arena_begin, _src.filename_arena.begin() + arena_end);
        out.filename_offsets.resize(count + 1);
        for( size_t i = 0; i <= count; ++i )
            out.filename_offsets[i] = _src.filename_offsets[_begin + i] - arena_begin;
    }
    else {
        out.filenames.assign(_src.filenames.begin() + _begin, _src.filenames.begin() + _end);
    }
    out.unix_modes.assign(_src.unix_modes.begin() + _begin, _src.unix_modes.begin() + _end);
    out.unix_types.assign(_src.unix_types.begin() + _begin, _src.unix_types.begin() + _end);

    for( const auto &[index, tags] : _src.tags )
        if( index >= _begin && index < _end )
            out.tags.emplace(index - _begin, tags);

    if( !_src.no_xattrs.empty() && count != 0 ) {
        out.ResizeNoXAttrs(count);
        for( size_t i = 0; i != count; ++i )
            if( _src.HasNoXAttrs(_begin + i) )
                out.SetNoXAttrs(i, true);
    }

    return out;
}
} // namespace nc::vfs
