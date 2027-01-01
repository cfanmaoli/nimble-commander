// Copyright (C) 2014-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Cache.h"
#include <VFS/Log.h>
#include <algorithm>
#include <filesystem>
#include <optional>

namespace nc::vfs::ftp {

Entry::Entry(const std::string &_name) : name(_name)
{
}

void Entry::ToStat(VFSStat &_stat) const
{
    memset(&_stat, 0, sizeof(_stat));
    _stat.size = size;
    _stat.mode = mode;
    _stat.mtime.tv_sec = time;
    _stat.ctime.tv_sec = time;
    _stat.btime.tv_sec = time;
    _stat.atime.tv_sec = time;

    _stat.meaning.size = 1;
    _stat.meaning.mode = 1;
    _stat.meaning.mtime = _stat.meaning.ctime = _stat.meaning.btime = _stat.meaning.atime = 1;
}

void Directory::RebuildNameIndex()
{
    name_to_index.clear();
    name_to_index.reserve(entries.size());
    for( size_t i = 0; i < entries.size(); ++i )
        name_to_index.emplace(entries[i].name, i);
}

const Entry *Directory::EntryByName(const std::string &_name) const
{
    if( name_to_index.size() == entries.size() ) {
        const auto it = name_to_index.find(_name);
        if( it != name_to_index.end() && it->second < entries.size() && entries[it->second].name == _name )
            return &entries[it->second];
        return nullptr;
    }
    const auto i = std::ranges::find_if(entries, [&](auto &_e) { return _e.name == _name; });
    return i != end(entries) ? &(*i) : nullptr;
}

std::shared_ptr<Directory> Cache::FindDirectory(std::string_view _path) const noexcept
{
    const std::lock_guard<std::mutex> lock(m_CacheLock);

    return FindDirectoryInt(_path);
}

void Cache::MarkDirectoryDirty(std::string_view _path)
{
    if( _path.empty() || _path.front() != '/' )
        return;

    std::string normalized{_path};
    if( normalized.back() != '/' )
        normalized.push_back('/');

    const std::lock_guard<std::mutex> lock(m_CacheLock);
    if( const auto d = FindDirectoryInt(normalized) )
        d->dirty_structure = true;
}

std::shared_ptr<Directory> Cache::FindDirectoryInt(std::string_view _path) const noexcept
{
    if( _path.empty() || _path.front() != '/' )
        return nullptr;

    std::string normalized;
    std::string_view lookup = _path;
    if( _path.back() != '/' ) {
        normalized.assign(_path);
        normalized.push_back('/');
        lookup = normalized;
    }

    const auto i = m_Directories.find(lookup);
    if( i != m_Directories.end() )
        return i->second;

    return nullptr;
}

void Cache::InsertLISTDirectory(const char *_path, std::shared_ptr<Directory> _directory)
{
    Log::Trace("Cache::InsertLISTDirectory({}) called", _path);

    // TODO: also update ->parent_dir here

    if( _path == nullptr || _path[0] != '/' || !_directory )
        return;

    std::string dir = _path;
    if( dir.back() != '/' )
        dir.push_back('/');

    _directory->path = dir;
    _directory->RebuildNameIndex();

    const std::lock_guard<std::mutex> lock(m_CacheLock);

    const auto i = m_Directories.find(dir);
    if( i != m_Directories.end() )
        i->second = _directory;
    else
        m_Directories.emplace(dir, _directory);
}

void Cache::CommitNewFile(const std::string &_path)
{
    Log::Trace("Cache::CommitNewFile({}) called", _path);

    const std::filesystem::path p = _path;
    assert(p.is_absolute());

    std::filesystem::path dir_path = p.parent_path();
    if( dir_path != "/" )
        dir_path += "/";

    std::function<void(const std::string &)> cb;
    {
        const std::lock_guard<std::mutex> lock(m_CacheLock);
        const auto dir = FindDirectoryInt(dir_path.native());
        if( dir == nullptr )
            return;

        if( auto entry = dir->EntryByName(p.filename().native()) ) {
            entry->dirty = true;
            dir->has_dirty_items = true;
            return;
        }

        const auto copy = std::make_shared<Directory>(*dir);
        copy->entries.emplace_back(p.filename().native());
        copy->entries.back().mode = S_IFREG;
        copy->entries.back().dirty = true;
        copy->has_dirty_items = true;
        copy->name_to_index.emplace(copy->entries.back().name, copy->entries.size() - 1);

        m_Directories.find(dir_path.native())->second = copy;
        cb = m_Callback;
    }
    if( cb )
        cb(dir_path.native());
}

void Cache::MakeEntryDirty(const std::string &_path)
{
    Log::Trace("Cache::MakeEntryDirty({}) called", _path);
    const std::filesystem::path p = _path;
    assert(p.is_absolute());

    std::filesystem::path dir_path = p.parent_path();
    if( dir_path != "/" )
        dir_path += "/";

    const std::lock_guard<std::mutex> lock(m_CacheLock);
    const auto dir = FindDirectoryInt(dir_path.native());
    if( dir ) {
        auto entry = dir->EntryByName(p.filename().native());
        if( entry ) {
            entry->dirty = true;
            dir->has_dirty_items = true;
        }
    }
}

void Cache::CommitRMD(const std::string &_path)
{
    Log::Trace("Cache::CommitRMD({}) called", _path);
    std::function<void(const std::string &)> cb;
    std::string notify_dir;
    {
        const std::lock_guard<std::mutex> lock(m_CacheLock);
        const std::filesystem::path p_orig = _path;
        std::filesystem::path dir_path = p_orig.parent_path();
        if( dir_path != "/" )
            dir_path += "/";
        notify_dir = dir_path.native();

        EraseEntryInt(_path);

        std::filesystem::path p = _path;
        if( p != "/" )
            p += "/";

        const auto i = m_Directories.find(p.native());
        if( i != m_Directories.end() )
            m_Directories.erase(i);
        cb = m_Callback;
    }
    if( cb && !notify_dir.empty() )
        cb(notify_dir);
}

void Cache::CommitUnlink(std::string_view _path)
{
    Log::Trace("Cache::CommitUnlink({}) called", _path);
    std::function<void(const std::string &)> cb;
    std::string notify_dir;
    {
        const std::lock_guard<std::mutex> lock(m_CacheLock);
        const std::filesystem::path p_orig = _path;
        std::filesystem::path dir_path = p_orig.parent_path();
        if( dir_path != "/" )
            dir_path += "/";
        notify_dir = dir_path.native();
        EraseEntryInt(_path);
        cb = m_Callback;
    }
    if( cb && !notify_dir.empty() )
        cb(notify_dir);
}

void Cache::CommitMKD(const std::string &_path)
{
    Log::Trace("Cache::CommitMKD({}) called", _path);
    const std::filesystem::path p = _path;
    assert(p.is_absolute());

    std::filesystem::path dir_path = p.parent_path();
    if( dir_path != "/" )
        dir_path += "/";

    std::function<void(const std::string &)> cb;
    {
        const std::lock_guard<std::mutex> lock(m_CacheLock);
        const auto dir = FindDirectoryInt(dir_path.native());
        if( dir != nullptr ) {
            const auto copy = std::make_shared<Directory>(*dir);
            copy->entries.emplace_back(p.filename().native());
            copy->entries.back().mode = S_IFDIR;
            copy->entries.back().dirty = true;
            copy->has_dirty_items = true;
            copy->name_to_index.emplace(copy->entries.back().name, copy->entries.size() - 1);

            m_Directories.find(dir_path.native())->second = copy;
        }
        cb = m_Callback;
    }
    if( cb )
        cb(dir_path.native());
}

void Cache::CommitRename(const std::string &_old_path, const std::string &_new_path)
{
    Log::Trace("Cache::CommitRename({}, {}) called", _old_path, _new_path);
    std::filesystem::path old_path = _old_path;
    std::filesystem::path new_path = _new_path;
    assert(old_path.is_absolute() && new_path.is_absolute());

    const std::lock_guard<std::mutex> lock(m_CacheLock);

    std::filesystem::path old_par_path = old_path.parent_path();
    if( old_par_path != "/" )
        old_par_path += "/";
    std::filesystem::path new_par_path = new_path.parent_path();
    if( new_par_path != "/" )
        new_par_path += "/";

    const bool same_dir = old_path.parent_path() == new_path.parent_path();

    std::optional<Entry> old_entry;
    auto dir = FindDirectoryInt(old_par_path.native());
    if( dir ) {
        const auto copy = std::make_shared<Directory>();
        copy->path = dir->path;
        copy->dirty_structure = dir->dirty_structure;
        copy->has_dirty_items = dir->has_dirty_items;

        const std::string old_name = old_path.filename().native();
        const std::string target_name = new_path.filename().native();
        bool source_found = false;
        for( const auto &i : dir->entries ) {
            if( i.name != old_name ) {
                if( !same_dir || i.name != target_name )
                    copy->entries.emplace_back(i);
            }
            else if( same_dir ) {
                source_found = true;
                Entry e(target_name);
                e.size = i.size;
                e.time = i.time;
                e.mode = i.mode;
                e.dirty = i.dirty;
                copy->entries.push_back(std::move(e));
            }
            else {
                source_found = true;
                old_entry = i;
            }
        }

        if( same_dir && !source_found ) {
            // Source was missing from a stale cached listing; mark dirty so the next stat/list refreshes
            // from the server instead of reporting the overwritten target as ENOENT.
            copy->dirty_structure = true;
        }

        copy->RebuildNameIndex();
        m_Directories.find(old_par_path.native())->second = copy;
    }

    if( !same_dir ) {
        dir = FindDirectoryInt(new_par_path.native());
        if( dir ) {
            const auto copy = std::make_shared<Directory>();
            copy->path = dir->path;
            copy->dirty_structure = dir->dirty_structure;
            copy->has_dirty_items = dir->has_dirty_items;
            const std::string target_name = new_path.filename().native();
            for( const auto &i : dir->entries ) {
                if( i.name != target_name )
                    copy->entries.emplace_back(i);
            }

            if( old_entry ) {
                Entry e(target_name);
                e.size = old_entry->size;
                e.time = old_entry->time;
                e.mode = old_entry->mode;
                e.dirty = old_entry->dirty;
                if( e.dirty )
                    copy->has_dirty_items = true;
                copy->entries.push_back(std::move(e));
            }
            else {
                // Source entry wasn't cached; drop the overwritten target and mark destination dirty
                // so the next stat/list fetches the real entry from the server.
                copy->dirty_structure = true;
            }
            copy->RebuildNameIndex();

            m_Directories.find(new_par_path.native())->second = copy;
        }
    }

    // if _old_path was a dir and we have it in cache - need to rename it too
    if( old_path != "/" )
        old_path += "/";
    if( new_path != "/" )
        new_path += "/";
    const auto self_dir = m_Directories.find(old_path.c_str());
    if( self_dir != m_Directories.end() ) {
        const auto data = self_dir->second;
        m_Directories.erase(self_dir);
        if( data ) {
            auto moved = std::make_shared<Directory>(*data);
            moved->path = new_path.native();
            m_Directories.insert_or_assign(new_path.native(), std::move(moved));
        }
        else {
            m_Directories.insert_or_assign(new_path.native(), nullptr);
        }
    }
}

void Cache::EraseEntryInt(std::string_view _path)
{
    Log::Trace("Cache::EraseEntryInt({}) called", _path);
    const std::filesystem::path p = _path;
    assert(p.filename() != ""); // _path with no trailing slashes
    assert(p.is_absolute());

    // find and erase entry of this dir in parent dir if any
    std::filesystem::path dir_path = p.parent_path();
    if( dir_path != "/" )
        dir_path += "/";

    const auto dir = FindDirectoryInt(dir_path.native());
    if( dir ) {
        const auto copy = std::make_shared<Directory>();
        copy->path = dir->path;
        copy->dirty_structure = dir->dirty_structure;
        copy->has_dirty_items = dir->has_dirty_items;

        for( const auto &i : dir->entries )
            if( i.name != p.filename() )
                copy->entries.emplace_back(i);
        copy->RebuildNameIndex();
        m_Directories.find(dir_path.native())->second = copy;
    }
}

void Cache::SetChangesCallback(std::function<void(const std::string &_at_dir)> _handler)
{
    const std::lock_guard<std::mutex> lock(m_CacheLock);
    m_Callback = std::move(_handler);
}

} // namespace nc::vfs::ftp
