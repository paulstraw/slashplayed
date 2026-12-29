// Run on macOS with clang -fobjc-arc -O1 -framework Foundation -framework Metal.
// Exercise the installed blit hooks on Metal using small textures with known mip contents.
#include <assert.h>
#include "../generated/libspMetal.m"

@interface SPDeviceWithoutBC : NSObject
@property id<MTLDevice> backing;
@end

@implementation SPDeviceWithoutBC
- (BOOL)supportsBCTextureCompression { return NO; }
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor {
    return [self.backing newTextureWithDescriptor:descriptor];
}
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)descriptor {
    return [self.backing heapTextureSizeAndAlignWithDescriptor:descriptor];
}
- (id)forwardingTargetForSelector:(SEL)selector { return self.backing; }
@end

static id<MTLTexture> test_texture_levels(id<MTLDevice> device, unsigned drop, NSUInteger width, NSUInteger levels, uint8_t seed) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:width height:width mipmapped:YES];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    if (levels) desc.mipmapLevelCount = levels;
    id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    assert(tex);
    for (NSUInteger level = 0; level < tex.mipmapLevelCount; ++level) {
        NSUInteger side = width >> level;
        NSMutableData *pixels = [NSMutableData dataWithLength:side * side * 4];
        memset(pixels.mutableBytes, seed + level, pixels.length);
        [tex replaceRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:level withBytes:pixels.bytes
               bytesPerRow:side * 4];
    }
    if (drop) sp_bc_tag(tex, MTLPixelFormatBC3_RGBA, drop, NO);
    return tex;
}

static id<MTLTexture> test_texture(id<MTLDevice> device, unsigned drop, NSUInteger width, uint8_t seed) {
    return test_texture_levels(device, drop, width, 0, seed);
}

static void check_pixel(id<MTLTexture> tex, NSUInteger level, uint8_t expected) {
    uint8_t pixel[4] = {0};
    MTLRegion region = MTLRegionMake2D(0, 0, 1, 1);
    sp_bc_get_orig(tex, @selector(getBytes:bytesPerRow:fromRegion:mipmapLevel:), pixel, sizeof pixel, region, level);
    if (pixel[0] != expected) {
        fprintf(stderr, "mip %lu: expected byte %u, got %u\n", (unsigned long)level, expected, pixel[0]);
        exit(1);
    }
}

static void run_blit(id<MTLCommandQueue> queue, void (^encode)(id<MTLBlitCommandEncoder>)) {
    id<MTLCommandBuffer> cb = getenv("SP_TEST_UNRETAINED_BLITS") ? [queue commandBufferWithUnretainedReferences]
                                                                 : [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    assert(blit);
    encode(blit);
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "blit failed: %s\n", cb.error.description.UTF8String);
        exit(1);
    }
}

static void check_map_tiles(id<MTLDevice> shimDevice) {
    // The map uses 256-pixel tiles and smaller overlays. Check the real creation path,
    // including the actual dimensions exposed to the compositor after BC decoding.
    for (unsigned w = 128; w <= 256; w *= 2) {
        for (unsigned h = 128; h <= 256; h *= 2) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC3_RGBA
                                                                                       width:w height:h mipmapped:YES];
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageShaderRead;
            d.mipmapLevelCount = MIN(w, h) == 128 ? 6 : 7;
            id<MTLTexture> tex = [shimDevice newTextureWithDescriptor:d];
            assert(tex.width == w && tex.height == h && tex.mipmapLevelCount == d.mipmapLevelCount);
            assert(sp_bc_texture_drop(tex) == 0);
            d.pixelFormat = MTLPixelFormatBC1_RGBA;
            tex = [shimDevice newTextureWithDescriptor:d];
            assert(tex.width == w && tex.height == h && tex.mipmapLevelCount == d.mipmapLevelCount);
            d.mipmapLevelCount++;
            assert(sp_bc_desc_drop(d) == 1);
            d.mipmapLevelCount--;
            d.width = 512;
            assert(sp_bc_desc_drop(d) == 1);
        }
    }
}

static void check_uploads(id<MTLDevice> shimDevice, id<MTLCommandQueue> queue) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC3_RGBA
                                                                                 width:128 height:128 mipmapped:YES];
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [shimDevice newTextureWithDescriptor:desc];
    assert(tex && tex.width == 64 && tex.height == 64 && tex.mipmapLevelCount == desc.mipmapLevelCount - 1);
    assert(tex.pixelFormat == MTLPixelFormatRGBA8Unorm);

    const uint8_t red[16] = {255, [9] = 0xf8};
    const uint8_t blue[16] = {255, [8] = 0x1f};
    MTLRegion tile = MTLRegionMake2D(0, 0, 4, 4);
    [tex replaceRegion:tile mipmapLevel:1 withBytes:red bytesPerRow:sizeof red];
    [tex replaceRegion:tile mipmapLevel:2 slice:0 withBytes:red bytesPerRow:sizeof red bytesPerImage:0];
    [tex replaceRegion:tile mipmapLevel:0 withBytes:blue bytesPerRow:sizeof blue];
    check_pixel(tex, 0, 255);
    check_pixel(tex, 1, 255);

    id<MTLTexture> twin = [shimDevice newTextureWithDescriptor:desc];
    assert(twin.mipmapLevelCount == 7);
    MTLRegion one = MTLRegionMake2D(0, 0, 1, 1);
    [tex replaceRegion:one mipmapLevel:7 withBytes:red bytesPerRow:sizeof red];
    [twin replaceRegion:one mipmapLevel:7 withBytes:blue bytesPerRow:sizeof blue];
    check_pixel(tex, 6, 255);
    check_pixel(twin, 6, 0);
    run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
        [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 toTexture:twin destinationSlice:0 destinationLevel:0
                       sliceCount:1 levelCount:tex.mipmapLevelCount];
    });
    check_pixel(twin, 0, 255);
    check_pixel(twin, 6, 255);

    id<MTLBuffer> staging = [shimDevice newBufferWithLength:256 options:MTLResourceStorageModeShared];
    assert(staging.contents);
    for (NSUInteger offset = 0; offset < staging.length; offset += sizeof blue)
        memcpy((uint8_t *)staging.contents + offset, blue, sizeof blue);
    run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
        [blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:256 sourceBytesPerImage:0
                 sourceSize:MTLSizeMake(64, 4, 1) toTexture:tex destinationSlice:0 destinationLevel:1
           destinationOrigin:MTLOriginMake(0, 0, 0)];
    });
    check_pixel(tex, 0, 0);
    check_pixel(tex, 1, 255);
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) {
            fputs("Skipping mip copy tests: no Metal device\n", stderr);
            return 77;
        }
        SPDeviceWithoutBC *shimDevice = [SPDeviceWithoutBC new];
        shimDevice.backing = device;
        sp_bc_trim_top_mip = YES;
        sp_bc_install((id<MTLDevice>)shimDevice);
        id<MTLCommandQueue> queue = [device newCommandQueue];
        check_map_tiles((id<MTLDevice>)shimDevice);
        check_uploads((id<MTLDevice>)shimDevice, queue);
        id<MTLTexture> src = test_texture(device, 1, 64, 40);
        id<MTLTexture> dst = test_texture(device, 1, 64, 10);
        MTLOrigin zero = MTLOriginMake(0, 0, 0);

        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:src sourceSlice:0 sourceLevel:1 sourceOrigin:zero sourceSize:MTLSizeMake(16, 16, 1)
                        toTexture:dst destinationSlice:0 destinationLevel:1 destinationOrigin:zero];
        });
        check_pixel(dst, 0, 40);
        check_pixel(dst, 1, 11);

        dst = test_texture(device, 1, 64, 10);
        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:MTLSizeMake(16, 16, 1)
                        toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
            [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:dst destinationSlice:0 destinationLevel:0
                       sliceCount:1 levelCount:1];
        });
        check_pixel(dst, 0, 10);

        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:dst destinationSlice:0 destinationLevel:0
                       sliceCount:1 levelCount:3];
            [blit copyFromTexture:src sourceSlice:0 sourceLevel:5 toTexture:dst destinationSlice:0 destinationLevel:5
                       sliceCount:1 levelCount:2];
        });
        check_pixel(dst, 1, 41);
        check_pixel(dst, 2, 12);
        check_pixel(dst, 4, 44);
        check_pixel(dst, 5, 45);
        check_pixel(dst, 6, 16);

        id<MTLTexture> full = test_texture(device, 0, 128, 80);
        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:full sourceSlice:0 sourceLevel:0 toTexture:dst destinationSlice:0 destinationLevel:0
                       sliceCount:1 levelCount:8];
        });
        check_pixel(dst, 0, 81);
        check_pixel(dst, 6, 87);

        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:full destinationSlice:0 destinationLevel:0
                       sliceCount:1 levelCount:8];
        });
        check_pixel(full, 0, 80);
        check_pixel(full, 1, 40);
        check_pixel(full, 7, 46);

        dst = test_texture(device, 1, 64, 10);
        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:src toTexture:dst];
        });
        check_pixel(dst, 0, 40);
        check_pixel(dst, 6, 46);

        id<MTLTexture> nativeDst = test_texture(device, 0, 128, 10);
        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:src toTexture:nativeDst];
            [blit copyFromTexture:full sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:MTLSizeMake(16, 16, 1)
                        toTexture:nativeDst destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
        });
        check_pixel(nativeDst, 0, 80);
        check_pixel(nativeDst, 1, 40);
        check_pixel(nativeDst, 7, 46);

        id<MTLTexture> removed = [src newTextureViewWithPixelFormat:MTLPixelFormatBC3_RGBA textureType:MTLTextureType2D
                                                            levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
        assert(removed);
        id<MTLTexture> singleLarge = test_texture_levels(device, 0, 128, 1, 51);
        id<MTLTexture> singleSmall = test_texture_levels(device, 1, 64, 1, 64);
        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:removed toTexture:singleSmall];
        });
        check_pixel(singleSmall, 0, 64);
        id<MTLTexture> backingView = [removed newTextureViewWithPixelFormat:removed.pixelFormat];
        assert(backingView);
        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:backingView toTexture:singleSmall];
        });
        check_pixel(singleSmall, 0, 64);
        id<MTLTexture> backingChain = [src newTextureViewWithPixelFormat:src.pixelFormat];
        assert(backingChain);
        uint8_t pixel[4] = {0};
        [backingChain getBytes:pixel bytesPerRow:sizeof pixel fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:1];
        assert(pixel[0] == 40);
        id<MTLBuffer> buffer = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:backingChain sourceSlice:0 sourceLevel:1 sourceOrigin:zero sourceSize:MTLSizeMake(1, 1, 1)
                         toBuffer:buffer destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:0];
        });
        assert(((uint8_t *)buffer.contents)[0] == 40);
        run_blit(queue, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:singleSmall toTexture:singleLarge];
            [blit copyFromTexture:singleLarge toTexture:singleSmall];
        });
        check_pixel(singleLarge, 0, 51);
        check_pixel(singleSmall, 0, 64);
        puts("Metal mip copy tests passed");
    }
}
