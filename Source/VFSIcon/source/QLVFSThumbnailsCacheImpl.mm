// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/QLVFSThumbnailsCacheImpl.h>
#include "DirectImageThumbnail.h"
#include "RequestTimeoutManager.h"
#include <Base/algo.h>
#include <ImageIO/ImageIO.h>
#include <QuickLookThumbnailing/QuickLookThumbnailing.h>
#include <VFSIcon/Log.h>
#include <atomic>
#include <filesystem>
#include <memory>
#include <optional>
#include <utility>

namespace nc::vfsicon {

static void GenerateVFSQuickLookThumbnailAsync(NSURL *_url, CGSize _size, void (^_callback)(NSImage *))
{
    QLThumbnailGenerationRequest *const request = [[QLThumbnailGenerationRequest alloc]
          initWithFileAtURL:_url
                       size:_size
                      scale:1.0
        representationTypes:QLThumbnailGenerationRequestRepresentationTypeThumbnail];
    request.iconMode = YES;
    const auto completed = std::make_shared<std::atomic_bool>(false);
    struct VFSTimeoutSlot {
        std::mutex lock;
        uint64_t token = 0;
        bool finished = false;
    };
    auto timeout_slot = std::make_shared<VFSTimeoutSlot>();

    [[QLThumbnailGenerator sharedGenerator]
        generateBestRepresentationForRequest:request
                           completionHandler:^(QLThumbnailRepresentation *_Nullable representation,
                                               NSError *_Nullable error) {
                             uint64_t token_to_unregister = 0;
                             {
                                 const std::lock_guard slot_guard{timeout_slot->lock};
                                 timeout_slot->finished = true;
                                 token_to_unregister = std::exchange(timeout_slot->token, 0);
                             }
                             if( token_to_unregister != 0 )
                                 detail::RequestTimeoutManager::Shared().Unregister(token_to_unregister);

                             NSImage *image = nil;
                             if( representation != nil )
                                 image = [[NSImage alloc] initWithCGImage:representation.CGImage size:_size];
                             if( error != nil )
                                 Log::Warn("QuickLook thumbnail generation failed: {}",
                                           error.localizedDescription.UTF8String);
                             if( !completed->exchange(true) )
                                 _callback(image);
                           }];

    bool already_finished = false;
    {
        const std::lock_guard slot_guard{timeout_slot->lock};
        already_finished = timeout_slot->finished;
    }
    if( !already_finished ) {
        const uint64_t token =
            detail::RequestTimeoutManager::Shared().Register(std::chrono::seconds{15}, [completed, request, _callback] {
                if( !completed->exchange(true) ) {
                    [[QLThumbnailGenerator sharedGenerator] cancelRequest:request];
                    _callback(nil);
                }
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

static NSImage *DecodeVFSImageInMemory(std::shared_ptr<std::vector<uint8_t>> _data, int _px_size)
{
    if( !_data || _data->empty() || _px_size <= 0 )
        return nil;

    NSImage *result = nil;
    @autoreleasepool {
        NSData *const ns_data = [[NSData alloc] initWithBytesNoCopy:_data->data()
                                                             length:_data->size()
                                                        deallocator:^(void *, NSUInteger) {
                                                          (void)_data;
                                                        }];
        if( ns_data == nil )
            return nil;
        const CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)ns_data, nullptr);
        if( source == nullptr )
            return nil;
        result = detail::ProduceThumbnailFromImageSource(source, _px_size);
        CFRelease(source);
    }
    return result;
}

QLVFSThumbnailsCacheImpl::QLVFSThumbnailsCacheImpl(const std::shared_ptr<utility::BriefOnDiskStorage> &_temp_storage)
    : m_State(std::make_shared<State>()), m_TempStorage(_temp_storage)
{
}

QLVFSThumbnailsCacheImpl::~QLVFSThumbnailsCacheImpl() = default;

NSImage *QLVFSThumbnailsCacheImpl::ThumbnailIfHas(const std::string &_file_path, VFSHost &_host, int _px_size)
{
    const auto key = MakeKey(_file_path, _host, _px_size);
    const auto lock = std::lock_guard{m_State->lock};
    if( auto *const found = m_State->thumbnails.find(key) )
        return *found;
    return nil;
}

std::string QLVFSThumbnailsCacheImpl::MakeKey(const std::string &_file_path, VFSHost &_host, int _px_size)
{
    auto key = _host.MakePathVerbose(_file_path);
    key += '\001';
    key += std::to_string(_px_size);
    return key;
}

std::expected<std::vector<uint8_t>, Error> QLVFSThumbnailsCacheImpl::ReadEntireFile(const std::string &_path,
                                                                                    VFSHost &_host)
{
    const std::expected<std::shared_ptr<VFSFile>, Error> file = _host.CreateFile(_path);
    if( !file )
        return std::unexpected(file.error());

    if( const std::expected<void, Error> rc = (*file)->Open(VFSFlags::OF_Read) ) {
        return (*file)->ReadFile();
    }
    else {
        return std::unexpected(rc.error());
    }
}

void QLVFSThumbnailsCacheImpl::ProduceThumbnailAsync(const std::string &_file_path,
                                                     VFSHost &_host,
                                                     int _px_size,
                                                     ThumbnailCallback _callback)
{
    if( !_callback )
        return;

    const auto state = m_State;
    const std::string key = MakeKey(_file_path, _host, _px_size);
    {
        NSImage *cached = nil;
        ThumbnailCallback immediate_callback;
        bool coalesced = false;
        {
            const auto lock = std::lock_guard{state->lock};
            if( auto *const found = state->thumbnails.find(key); found != nullptr && *found != nil ) {
                cached = *found;
                immediate_callback = std::move(_callback);
            }
            else if( const auto it = state->in_flight.find(key); it != state->in_flight.end() ) {
                it->second.emplace_back(std::move(_callback));
                coalesced = true;
            }
            else {
                std::vector<ThumbnailCallback> waiters;
                waiters.emplace_back(std::move(_callback));
                state->in_flight.emplace(key, std::move(waiters));
            }
        }
        if( cached != nil ) {
            immediate_callback(cached);
            return;
        }
        if( coalesced )
            return;
    }

    auto finish = [state, key](NSImage *_image) {
        std::vector<ThumbnailCallback> waiters;
        {
            const auto lock = std::lock_guard{state->lock};
            if( _image != nil )
                state->thumbnails.insert(key, _image);
            if( const auto it = state->in_flight.find(key); it != state->in_flight.end() ) {
                waiters = std::move(it->second);
                state->in_flight.erase(it);
            }
        }
        for( auto &waiter : waiters )
            waiter(_image);
    };

    bool finished_or_handed_off = false;
    const auto cleanup_guard = at_scope_end([&] {
        if( !finished_or_handed_off ) {
            finished_or_handed_off = true;
            try {
                finish(nil);
            } catch( ... ) {
            }
        }
    });

    try {
        @try {
            auto data = ReadEntireFile(_file_path, _host);
            if( !data.has_value() ) {
                finished_or_handed_off = true;
                finish(nil);
                return;
            }

            const std::string extension = std::filesystem::path(_file_path).extension();
            const std::string_view ext_no_dot =
                (!extension.empty() && extension.front() == '.') ? std::string_view{extension}.substr(1) : extension;
            auto shared_data = std::make_shared<std::vector<uint8_t>>(std::move(*data));

            if( detail::IsDirectImageExtension(ext_no_dot) ) {
                if( NSImage *const direct_img = DecodeVFSImageInMemory(shared_data, _px_size) ) {
                    finished_or_handed_off = true;
                    finish(direct_img);
                    return;
                }
            }

            if( !m_TempStorage ) {
                finished_or_handed_off = true;
                finish(nil);
                return;
            }

            auto placement = m_TempStorage->PlaceWithExtension(shared_data->data(), shared_data->size(), extension);
            if( !placement.has_value() ) {
                finished_or_handed_off = true;
                finish(nil);
                return;
            }

            // QLThumbnailGenerator reads the URL asynchronously. PlacementResult deletes the temporary
            // file in its destructor, so keep it alive until QL finishes, then reset immediately.
            auto placement_result =
                std::make_shared<std::optional<nc::utility::BriefOnDiskStorage::PlacementResult>>(std::move(placement));

            const std::string &temp_path = (*placement_result)->Path();
            NSString *const ns_path = [NSString stringWithUTF8String:temp_path.c_str()];
            if( ns_path == nil ) {
                placement_result->reset();
                finished_or_handed_off = true;
                finish(nil);
                return;
            }

            NSURL *const url = [NSURL fileURLWithPath:ns_path];
            if( url == nil ) {
                placement_result->reset();
                finished_or_handed_off = true;
                finish(nil);
                return;
            }

            GenerateVFSQuickLookThumbnailAsync(
                url, CGSizeMake(static_cast<double>(_px_size), static_cast<double>(_px_size)), ^(NSImage *image) {
                  placement_result->reset();
                  finish(image);
                });
            finished_or_handed_off = true;
        } @catch( NSException *ex ) {
            Log::Error("ProduceThumbnailAsync(): Objective-C exception caught: {}",
                       ex.reason != nil ? ex.reason.UTF8String : "unknown");
        }
    } catch( const std::exception &ex ) {
        Log::Error("ProduceThumbnailAsync(): exception caught: '{}'", ex.what());
    } catch( ... ) {
        Log::Error("ProduceThumbnailAsync(): unknown exception caught");
    }
}

} // namespace nc::vfsicon
