// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <ImageIO/ImageIO.h>
#include <algorithm>
#include <cctype>
#include <string_view>

namespace nc::vfsicon::detail {

inline bool IsDirectImageExtension(std::string_view _extension) noexcept
{
    static constexpr std::string_view extensions[] = {
        "jpg", "jpeg", "png", "gif", "heic", "heif", "tif", "tiff", "bmp", "webp", "raw",
        "cr2", "nef",  "dng", "arw", "orf",  "raf",  "rw2", "pef",  "srw", "ico",
    };
    if( _extension.empty() || _extension.size() > 5 )
        return false;

    char lower[6] = {};
    for( size_t i = 0; i != _extension.size(); ++i )
        lower[i] = static_cast<char>(std::tolower(static_cast<unsigned char>(_extension[i])));

    const std::string_view normalized{lower, _extension.size()};
    for( const auto candidate : extensions )
        if( normalized == candidate )
            return true;
    return false;
}

// Returns true when a thumbnail smaller than `_px_size` should trigger a full-image decode
// (e.g. a tiny embedded EXIF thumbnail inside a larger photo), and false when the source image's
// native max dimension is already <= `_thumb_max` (avoiding double-decoding small PNG/GIF/WebP/ICO).
inline bool ShouldFallbackToFullImageDecode(CGImageSourceRef _source, size_t _thumb_max, int _px_size)
{
    if( _thumb_max >= static_cast<size_t>(_px_size) )
        return false;
    const CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(_source, 0, nullptr);
    if( props == nullptr )
        return true;
    NSDictionary *const ns_props = (__bridge_transfer NSDictionary *)props;
    NSNumber *const pw = ns_props[(__bridge NSString *)kCGImagePropertyPixelWidth];
    NSNumber *const ph = ns_props[(__bridge NSString *)kCGImagePropertyPixelHeight];
    if( ![pw isKindOfClass:NSNumber.class] || ![ph isKindOfClass:NSNumber.class] )
        return true;
    const size_t native_max = std::max<size_t>(pw.unsignedLongValue, ph.unsignedLongValue);
    if( native_max == 0 )
        return true;
    return native_max > _thumb_max;
}

// Decodes a thumbnail from an existing CGImageSourceRef. Prefers embedded thumbnails via
// kCGImageSourceCreateThumbnailFromImageIfAbsent and only falls back to full-image decoding
// (kCGImageSourceCreateThumbnailFromImageAlways) when no thumbnail was produced or an embedded
// thumbnail is smaller than both the requested pixel size and the source's native resolution.
inline NSImage *ProduceThumbnailFromImageSource(CGImageSourceRef _source, int _px_size)
{
    if( _source == nullptr || _px_size <= 0 )
        return nil;

    NSImage *result = nil;
    @autoreleasepool {
        NSDictionary *const fast_options = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageIfAbsent: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(_px_size),
            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
        };
        CGImageRef thumbnail = CGImageSourceCreateThumbnailAtIndex(_source, 0, (__bridge CFDictionaryRef)fast_options);
        const bool needs_full_decode =
            (thumbnail == nullptr) ||
            ShouldFallbackToFullImageDecode(
                _source, std::max(CGImageGetWidth(thumbnail), CGImageGetHeight(thumbnail)), _px_size);
        if( needs_full_decode ) {
            NSDictionary *const full_options = @{
                (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
                (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(_px_size),
                (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
            };
            if( const CGImageRef full_thumbnail =
                    CGImageSourceCreateThumbnailAtIndex(_source, 0, (__bridge CFDictionaryRef)full_options) ) {
                if( thumbnail != nullptr )
                    CGImageRelease(thumbnail);
                thumbnail = full_thumbnail;
            }
        }
        if( thumbnail == nullptr )
            return nil;

        const CGFloat source_width = static_cast<CGFloat>(CGImageGetWidth(thumbnail));
        const CGFloat source_height = static_cast<CGFloat>(CGImageGetHeight(thumbnail));
        if( source_width <= 0.0 || source_height <= 0.0 ) {
            CGImageRelease(thumbnail);
            return nil;
        }
        const CGFloat scale = static_cast<CGFloat>(_px_size) / std::max(source_width, source_height);
        result = [[NSImage alloc] initWithCGImage:thumbnail
                                             size:NSMakeSize(source_width * scale, source_height * scale)];
        CGImageRelease(thumbnail);
    }
    return result;
}

} // namespace nc::vfsicon::detail
