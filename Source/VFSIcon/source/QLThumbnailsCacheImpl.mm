// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/QLThumbnailsCacheImpl.h>
#include <VFSIcon/Log.h>
#include "RequestTimeoutManager.h"
#include <QuickLookThumbnailing/QuickLookThumbnailing.h>
#include <sys/stat.h>
#include <Base/algo.h>
#include <utility>

namespace nc::vfsicon {

static void hash_combine(size_t & /*unused*/)
{
}

template <typename T, typename... Rest>
static void hash_combine(size_t &seed, const T &v, Rest... rest)
{
    const std::hash<T> hasher;
    seed ^= hasher(v) + 0x9e3779b9 + (seed << 6) + (seed >> 2);
    hash_combine(seed, rest...);
}

size_t QLThumbnailsCacheImpl::KeyHash::operator()(const Key &c) const noexcept
{
    return c.hash;
}

QLThumbnailsCacheImpl::Key::Key()
{
    static_assert(sizeof(Key) == 56);
    path = path_storage;
    hash_combine(hash, path, px_size);
}

QLThumbnailsCacheImpl::Key::Key(const Key &_key)
{
    if( _key.path.data() == _key.path_storage.data() ) {
        path_storage = _key.path_storage;
        path = path_storage;
    }
    else {
        assert(_key.path_storage.empty());
        path = _key.path;
    }
    px_size = _key.px_size;
    hash = _key.hash;
}

QLThumbnailsCacheImpl::Key::Key(Key &&_key) noexcept
{
    if( _key.path.data() == _key.path_storage.data() ) {
        path_storage = std::move(_key.path_storage);
        path = path_storage;
    }
    else {
        assert(_key.path_storage.empty());
        path = _key.path;
    }
    px_size = _key.px_size;
    hash = _key.hash;
}

QLThumbnailsCacheImpl::Key::Key(std::string_view _path, int _px_size, no_ownership_tag /*unused*/)
{
    px_size = _px_size;
    path = _path;
    hash_combine(hash, path, px_size);
}

QLThumbnailsCacheImpl::Key::Key(const std::string &_path, int _px_size)
{
    path_storage = _path;
    px_size = _px_size;
    path = path_storage;
    hash_combine(hash, path, px_size);
}

QLThumbnailsCacheImpl::Key &QLThumbnailsCacheImpl::Key::operator=(const Key &_rhs)
{
    if( _rhs.path.data() == _rhs.path_storage.data() ) {
        path_storage = _rhs.path_storage;
        path = path_storage;
    }
    else {
        assert(_rhs.path_storage.empty());
        path = _rhs.path;
        path_storage.clear();
    }
    px_size = _rhs.px_size;
    hash = _rhs.hash;
    return *this;
}

bool QLThumbnailsCacheImpl::Key::operator==(const Key &_rhs) const noexcept
{
    return hash == _rhs.hash && px_size == _rhs.px_size && path == _rhs.path;
}

bool QLThumbnailsCacheImpl::Key::operator!=(const Key &_rhs) const noexcept
{
    return !(*this == _rhs);
}

static QLThumbnailGenerationRequest *
GenerateQuickLookThumbnailAsync(NSURL *_url, CGSize _size, void (^_callback)(NSImage *))
{
    QLThumbnailGenerationRequest *const request = [[QLThumbnailGenerationRequest alloc]
          initWithFileAtURL:_url
                       size:_size
                      scale:1.0
        representationTypes:QLThumbnailGenerationRequestRepresentationTypeThumbnail];
    request.iconMode = YES;
    [[QLThumbnailGenerator sharedGenerator]
        generateBestRepresentationForRequest:request
                           completionHandler:^(QLThumbnailRepresentation *_Nullable representation,
                                               NSError *_Nullable error) {
                             NSImage *image = nil;
                             if( representation != nil )
                                 image = [[NSImage alloc] initWithCGImage:representation.CGImage size:_size];
                             if( error != nil )
                                 Log::Warn("QuickLook thumbnail generation failed: {}",
                                           error.localizedDescription.UTF8String);
                             _callback(image);
                           }];
    return request;
}

static std::optional<QLThumbnailsCache::FileStateHint> ReadFileState(const std::string &_file_path)
{
    Log::Trace("ReadFileState(): requested a state for '{}'", _file_path);
    struct stat st;
    if( stat(_file_path.c_str(), &st) != 0 ) {
        Log::Warn("ReadFileState(): failed to stat() at '{}'", _file_path);
        return std::nullopt; // for some reason the file is not accessible - can't do anything
    }
    QLThumbnailsCache::FileStateHint hint;
    hint.size = static_cast<uint64_t>(st.st_size);
    hint.mtime = static_cast<uint64_t>(st.st_mtime);
    hint.flags = st.st_flags;
    return hint;
}

NSImage *QLThumbnailsCacheImpl::ThumbnailIfHas(const std::string &_filename, int _px_size)
{
    Log::Trace("ThumbnailIfHas(): called for '{}' ({}px)", _filename, _px_size);
    const auto temp_key = Key{std::string_view{_filename}, _px_size, Key::no_ownership};
    const auto lock = std::lock_guard{m_State->items_lock};
    if( auto *const found = m_State->items.find(temp_key) ) { // single O(1) lookup
        Log::Trace("ThumbnailIfHas(): found a cached entry for '{}' ({}px)", _filename, _px_size);
        assert(*found != nullptr);
        return (*found)->image;
    }
    Log::Trace("ThumbnailIfHas(): doesn't have a cached entry for '{}' ({}px)", _filename, _px_size);
    return nil;
}

NSImage *QLThumbnailsCacheImpl::ThumbnailIfFresh(const std::string &_filename, int _px_size, const FileStateHint &_hint)
{
    const auto temp_key = Key{std::string_view{_filename}, _px_size, Key::no_ownership};
    const auto lock = std::lock_guard{m_State->items_lock};
    if( auto *const found = m_State->items.find(temp_key) ) {
        const auto &info = *found;
        assert(info != nullptr);
        if( info->file_size == _hint.size && info->mtime == _hint.mtime && info->flags == _hint.flags &&
            info->image != nil )
            return info->image;
    }
    return nil;
}

void QLThumbnailsCacheImpl::StoreThumbnail(const std::string &_filename,
                                           int _px_size,
                                           const FileStateHint &_hint,
                                           NSImage *_image)
{
    if( _image == nil )
        return;
    const auto temp_key = Key{std::string_view{_filename}, _px_size, Key::no_ownership};
    const auto lock = std::lock_guard{m_State->items_lock};
    base::intrusive_ptr<Info> info;
    if( auto *const found = m_State->items.find(temp_key) ) {
        info = *found;
    }
    else {
        auto key = Key{_filename, _px_size};
        info = base::intrusive_ptr{new Info};
        m_State->items.insert(std::move(key), info);
    }
    assert(info != nullptr);
    info->image = _image;
    info->file_size = _hint.size;
    info->mtime = _hint.mtime;
    info->flags = _hint.flags;
}

QLThumbnailsCacheImpl::QLThumbnailsCacheImpl() : m_State(std::make_shared<State>())
{
}

QLThumbnailsCacheImpl::~QLThumbnailsCacheImpl() = default;

void QLThumbnailsCacheImpl::ProduceThumbnailAsync(const std::string &_filename,
                                                  int _px_size,
                                                  const std::optional<FileStateHint> &_hint,
                                                  ThumbnailCallback _callback)
{
    if( !_callback )
        return;

    const auto file_state = _hint ? _hint : ReadFileState(_filename);
    if( !file_state.has_value() ) {
        _callback(nil);
        return;
    }

    const auto state = m_State;
    const auto temp_key = Key{std::string_view{_filename}, _px_size, Key::no_ownership};
    std::unique_lock lock{state->items_lock};
    base::intrusive_ptr<Info> info;
    if( auto *const found = state->items.find(temp_key) ) {
        info = *found;
    }
    else {
        auto key = Key{_filename, _px_size};
        info = base::intrusive_ptr{new Info};
        state->items.insert(std::move(key), info);
    }
    assert(info != nullptr);

    if( info->file_size == file_state->size && info->mtime == file_state->mtime && info->flags == file_state->flags ) {
        NSImage *const image = info->image;
        lock.unlock();
        _callback(image);
        return;
    }

    if( info->is_in_work.test_and_set() ) {
        info->waiters.emplace_back(std::move(_callback));
        return;
    }

    const uint64_t generation = ++info->generation;
    const uint64_t requested_size = file_state->size;
    const uint64_t requested_mtime = file_state->mtime;
    const uint32_t requested_flags = file_state->flags;
    info->waiters.emplace_back(std::move(_callback));
    lock.unlock();

    NSURL *const url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:_filename.c_str()]];
    if( url == nil ) {
        std::vector<ThumbnailCallback> waiters;
        NSImage *result_image = nil;
        {
            const std::lock_guard guard{state->items_lock};
            if( info->generation != generation )
                return;
            info->generation++;
            result_image = info->image;
            waiters = std::move(info->waiters);
            info->is_in_work.clear();
        }
        for( auto &waiter : waiters )
            waiter(result_image);
        return;
    }

    struct TimeoutSlot {
        std::mutex lock;
        uint64_t token = 0;
        bool finished = false;
    };
    auto timeout_slot = std::make_shared<TimeoutSlot>();

    const CGSize size = NSMakeSize(_px_size, _px_size);
    QLThumbnailGenerationRequest *const request = GenerateQuickLookThumbnailAsync(url, size, ^(NSImage *image) {
      uint64_t token_to_unregister = 0;
      {
          const std::lock_guard slot_guard{timeout_slot->lock};
          timeout_slot->finished = true;
          token_to_unregister = std::exchange(timeout_slot->token, 0);
      }
      if( token_to_unregister != 0 )
          detail::RequestTimeoutManager::Shared().Unregister(token_to_unregister);

      std::vector<ThumbnailCallback> waiters;
      NSImage *result_image = nil;
      {
          const std::lock_guard guard{state->items_lock};
          if( info->generation != generation )
              return; // timed out or superseded by a newer request
          if( image != nil ) {
              info->image = image;
              info->file_size = requested_size;
              info->mtime = requested_mtime;
              info->flags = requested_flags;
              result_image = image;
          }
          else {
              // Do not mark a failed request as up-to-date; keep the previous state so that a
              // later request retries. Waiters still get the old image instead of a blank icon.
              result_image = info->image;
          }
          info->generation++;
          waiters = std::move(info->waiters);
          info->is_in_work.clear();
      }
      for( auto &waiter : waiters )
          waiter(result_image);
    });

    bool already_finished = false;
    {
        const std::lock_guard slot_guard{timeout_slot->lock};
        already_finished = timeout_slot->finished;
    }
    if( !already_finished ) {
        const uint64_t token = detail::RequestTimeoutManager::Shared().Register(
            std::chrono::seconds{15}, [state, info, generation, request] {
                std::vector<ThumbnailCallback> waiters;
                NSImage *result_image = nil;
                {
                    const std::lock_guard guard{state->items_lock};
                    if( info->generation != generation )
                        return;
                    info->generation++;
                    result_image = info->image;
                    waiters = std::move(info->waiters);
                    info->is_in_work.clear();
                }
                [[QLThumbnailGenerator sharedGenerator] cancelRequest:request];
                for( auto &waiter : waiters )
                    waiter(result_image);
            });
        bool race_finished = false;
        {
            const std::lock_guard slot_guard{timeout_slot->lock};
            if( timeout_slot->finished )
                race_finished = true;
            else
                timeout_slot->token = token;
        }
        if( race_finished )
            detail::RequestTimeoutManager::Shared().Unregister(token);
    }
}

} // namespace nc::vfsicon
