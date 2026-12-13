// Copyright (C) 2014-2022 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/WorkspaceIconsCacheImpl.h>
#include <VFSIcon/Log.h>
#include <sys/stat.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Base/algo.h>

namespace nc::vfsicon {

WorkspaceIconsCacheImpl::WorkspaceIconsCacheImpl(FileStateReader &_file_state_reader, IconBuilder &_icon_builder)
    : m_FileStateReader(_file_state_reader), m_IconBuilder(_icon_builder)
{
}

WorkspaceIconsCacheImpl::~WorkspaceIconsCacheImpl() = default;

NSImage *WorkspaceIconsCacheImpl::IconIfHas(const std::string &_file_path)
{
    Log::Trace("IconIfHas() called for '{}'", _file_path);
    const auto lock = std::lock_guard{m_ItemsLock};
    if( m_Items.count(_file_path) != 0 ) {      // O(1)
        const auto &info = m_Items[_file_path]; // O(1)
        assert(info != nullptr);
        Log::Trace("found, image={}", objc_bridge_cast<void>(info->image));
        return info->image;
    }
    Log::Trace("wasn't found");
    return nil;
}

NSImage *WorkspaceIconsCacheImpl::ProduceIcon(const std::string &_file_path)
{
    Log::Trace("ProduceIcon() called for '{}'", _file_path);
    auto lock = std::unique_lock{m_ItemsLock};
    if( m_Items.count(_file_path) ) {          // O(1)
        const auto info = m_Items[_file_path]; // acquiring a copy of intrusive_ptr **by*value**! O(1)
        lock.unlock();
        assert(info != nullptr);
        UpdateIfNeeded(_file_path, *info);
        const auto read_lock = std::lock_guard{m_ItemsLock};
        Log::Trace("found, image={}", objc_bridge_cast<void>(info->image));
        return info->image;
    }
    else {
        // insert dummy info into the structure, so no one else can try producing it
        // concurrently - prohibit wasting of resources
        Log::Trace("wasn't found");
        const auto info = base::intrusive_ptr{new Info};
        info->is_in_work.test_and_set();
        m_Items.insert(_file_path, info); // O(1)
        lock.unlock();
        ProduceNew(_file_path, *info);
        const auto read_lock = std::lock_guard{m_ItemsLock};
        return info->image;
    }
}

void WorkspaceIconsCacheImpl::UpdateIfNeeded(const std::string &_file_path, Info &_info)
{
    if( !_info.is_in_work.test_and_set() ) {
        const auto clear_lock = at_scope_end([&] { _info.is_in_work.clear(); });
        // we're first to take control of this item

        const auto file_state_hint = m_FileStateReader.ReadState(_file_path);
        if( !file_state_hint.has_value() )
            return; // can't proceed without recent information about the file.

        // check if cache is up-to-date
        if( _info.file_size == file_state_hint->size && _info.mtime == file_state_hint->mtime &&
            _info.mode == file_state_hint->mode && _info.flags == file_state_hint->flags ) {
            return; // is up-to-date => nothing to do
        }

        Log::Trace("not up-to-date, updating: '{}'", _file_path);

        _info.file_size = file_state_hint->size;
        _info.mtime = file_state_hint->mtime;
        _info.mode = file_state_hint->mode;
        _info.flags = file_state_hint->flags;

        // we prefer to keep the previous version of an icon in case if QL can't produce a new
        // version for the changed file.
        if( const auto new_image = m_IconBuilder.Build(_file_path) ) {
            const auto write_lock = std::lock_guard{m_ItemsLock};
            _info.image = new_image;
        }
        else {
            Log::Warn("failed to build at icon for '{}'", _file_path);
        }
    }
    else {
        // the item is currently in updating state, let's use the current image
        Log::Trace("currently already updating, skip: '{}'", _file_path);
    }
}

void WorkspaceIconsCacheImpl::ProduceNew(const std::string &_file_path, Info &_info)
{
    assert(_info.is_in_work.test_and_set() == true); // _info should be locked initially
    const auto clear_lock = at_scope_end([&] { _info.is_in_work.clear(); });

    // file must exist and be accessible
    const auto file_state_hint = m_FileStateReader.ReadState(_file_path);
    if( !file_state_hint.has_value() ) {
        Log::Warn("failed to get a file state hint for '{}'", _file_path);
        return;
    }

    _info.file_size = file_state_hint->size;
    _info.mtime = file_state_hint->mtime;
    _info.mode = file_state_hint->mode;
    _info.flags = file_state_hint->flags;
    NSImage *const built = m_IconBuilder.Build(_file_path); // img may be nil - it's ok
    {
        const auto write_lock = std::lock_guard{m_ItemsLock};
        _info.image = built;
    }

    if( built == nil ) {
        Log::Warn("failed to build at icon for '{}'", _file_path);
    }
}

namespace detail {

[[clang::no_destroy]] WorkspaceIconsCacheImplBase::FileStateReaderImpl
    WorkspaceIconsCacheImplBase::FileStateReaderImpl::instance;

std::optional<WorkspaceIconsCacheImplBase::FileStateHint>
WorkspaceIconsCacheImplBase::FileStateReaderImpl::ReadState(const std::string &_file_path)
{
    struct stat st;
    if( stat(_file_path.c_str(), &st) != 0 )
        return std::nullopt; // for some reason the file is not accessible - can't do anything

    FileStateHint hint;
    hint.size = static_cast<uint64_t>(st.st_size);
    hint.mtime = static_cast<uint64_t>(st.st_mtime);
    hint.mode = st.st_mode;
    hint.flags = st.st_flags;
    return hint;
}

[[clang::no_destroy]] WorkspaceIconsCacheImplBase::IconBuilderImpl
    WorkspaceIconsCacheImplBase::IconBuilderImpl::instance;

NSImage *WorkspaceIconsCacheImplBase::IconBuilderImpl::Build(const std::string &_file_path)
{
    static const auto workspace = NSWorkspace.sharedWorkspace;
    NSString *const ns_path = [NSString stringWithUTF8StdString:_file_path];
    if( ns_path == nil )
        return nil;
    NSImage *const image = [workspace iconForFile:ns_path];
    if( image == nil )
        return nil;
    // Materialize a pre-rasterized high-DPI bitmap (256x256 px) on the worker thread so List/Brief
    // and Gallery/Large views both blit crisply without lazy main-thread IconServices rasterization.
    NSRect rect = NSMakeRect(0, 0, 256, 256);
    if( const CGImageRef cg = [image CGImageForProposedRect:&rect context:nil hints:nil] ) {
        return [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(128, 128)];
    }
    return image;
}

} // namespace detail

} // namespace nc::vfsicon
