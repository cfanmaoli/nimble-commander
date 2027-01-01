// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace nc::vfsicon::detail {

constexpr size_t kIconSizeBucketCount = 3;
constexpr std::array<int, kIconSizeBucketCount> kIconBucketPixelSizes = {32, 64, 256};

constexpr size_t IconSizeBucketIndex(int _px_size) noexcept
{
    if( _px_size <= 32 )
        return 0;
    if( _px_size <= 64 )
        return 1;
    return 2;
}

constexpr int IconBucketPixelSize(size_t _bucket) noexcept
{
    return kIconBucketPixelSizes[_bucket < kIconSizeBucketCount ? _bucket : (kIconSizeBucketCount - 1)];
}

inline CGColorSpaceRef IconSRGBColorSpace() noexcept
{
    static const CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    return cs;
}

// Materializes `_source` into a concrete pixel-sized NSImage on the caller's thread so the main
// thread never triggers synchronous IconServices XPC or downsamples 512x512 icons into 16pt rows.
inline NSImage *RasterizeIconForPixelSize(NSImage *_source, int _target_px)
{
    if( _source == nil || _target_px <= 0 )
        return _source;

    // Passing a 1x identity CTM tells AppKit to interpret `proposed` directly as pixel dimensions
    // rather than multiplying by the main display's backing scale factor (which turned 256 into 512).
    NSRect proposed = NSMakeRect(0, 0, _target_px, _target_px);
    NSDictionary *const hints = @{NSImageHintCTM: [NSAffineTransform transform]};
    const CGImageRef cg = [_source CGImageForProposedRect:&proposed context:nil hints:hints];
    if( cg == nullptr )
        return _source;

    const size_t src_w = CGImageGetWidth(cg);
    const size_t src_h = CGImageGetHeight(cg);
    if( src_w == 0 || src_h == 0 )
        return _source;

    const size_t max_dim = std::max(src_w, src_h);
    const CGColorSpaceRef src_cs = CGImageGetColorSpace(cg);
    const bool already_exact_srgb32 = (max_dim == static_cast<size_t>(_target_px)) &&
                                      (CGImageGetBitsPerComponent(cg) == 8) && (CGImageGetBitsPerPixel(cg) == 32) &&
                                      (src_cs != nullptr) && (CGColorSpaceGetModel(src_cs) == kCGColorSpaceModelRGB);
    if( already_exact_srgb32 ) {
        return [[NSImage alloc]
            initWithCGImage:cg
                       size:NSMakeSize(static_cast<CGFloat>(src_w) * 0.5, static_cast<CGFloat>(src_h) * 0.5)];
    }

    const double scale = static_cast<double>(_target_px) / static_cast<double>(max_dim);
    const size_t dst_w = std::max<size_t>(1, static_cast<size_t>(std::lround(static_cast<double>(src_w) * scale)));
    const size_t dst_h = std::max<size_t>(1, static_cast<size_t>(std::lround(static_cast<double>(src_h) * scale)));

    const CGColorSpaceRef srgb = IconSRGBColorSpace();
    const uint32_t bitmap_info =
        static_cast<uint32_t>(kCGBitmapByteOrder32Little) | static_cast<uint32_t>(kCGImageAlphaPremultipliedFirst);
    const CGContextRef ctx = CGBitmapContextCreate(nullptr, dst_w, dst_h, 8, dst_w * 4, srgb, bitmap_info);
    if( ctx == nullptr ) {
        return [[NSImage alloc]
            initWithCGImage:cg
                       size:NSMakeSize(static_cast<CGFloat>(dst_w) * 0.5, static_cast<CGFloat>(dst_h) * 0.5)];
    }

    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, static_cast<CGFloat>(dst_w), static_cast<CGFloat>(dst_h)), cg);
    const CGImageRef normalized = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if( normalized == nullptr ) {
        return [[NSImage alloc]
            initWithCGImage:cg
                       size:NSMakeSize(static_cast<CGFloat>(dst_w) * 0.5, static_cast<CGFloat>(dst_h) * 0.5)];
    }

    NSImage *const result = [[NSImage alloc]
        initWithCGImage:normalized
                   size:NSMakeSize(static_cast<CGFloat>(dst_w) * 0.5, static_cast<CGFloat>(dst_h) * 0.5)];
    CGImageRelease(normalized);
    return result;
}

} // namespace nc::vfsicon::detail
