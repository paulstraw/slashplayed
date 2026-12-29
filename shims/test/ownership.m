// Run on macOS with clang -fobjc-arc -O1 -Wno-unused-function -framework Foundation -framework Metal.
// Test the production hook without a GPU allocation or a game client.
#include <assert.h>

#include "../generated/libspMetal.m"

@interface SPTextureFactoryForTest : NSObject
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor;
- (id)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error;
@end

@implementation SPTextureFactoryForTest
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor {
    assert(descriptor.pixelFormat == MTLPixelFormatRGBA8Unorm);
    return [NSObject new];
}
- (id)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error {
    assert(data == dispatch_data_empty);
    if (error) *error = nil;
    return [NSObject new];
}
@end

@interface SPTextureWithNoStagingMemory : NSObject
@end

@implementation SPTextureWithNoStagingMemory
- (id)device { return self; }
- (MTLPixelFormat)pixelFormat { return MTLPixelFormatRGBA8Unorm; }
- (id)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options { return nil; }
- (void *)contents { return NULL; }
@end

static unsigned copies;

static void record_copy(id encoder, SEL selector, id src, NSUInteger offset, NSUInteger bpr, NSUInteger bpi,
                        MTLSize size, id tex, NSUInteger slice, NSUInteger level, MTLOrigin origin) {
    ++copies;
}

static void record_copy_opt(id encoder, SEL selector, id src, NSUInteger offset, NSUInteger bpr, NSUInteger bpi,
                            MTLSize size, id tex, NSUInteger slice, NSUInteger level, MTLOrigin origin,
                            MTLBlitOption options) {
    record_copy(encoder, selector, src, offset, bpr, bpi, size, tex, slice, level, origin);
}

static int test_failed_staging(void) {
    id encoder = [NSObject new];
    id texture = [SPTextureWithNoStagingMemory new];
    id src = [SPTextureWithNoStagingMemory new];
    SPBCTexture *info = [SPBCTexture new];
    info->bc = MTLPixelFormatBC3_RGBA;
    ++sp_bc_live;
    objc_setAssociatedObject(texture, sp_bc_key, info, OBJC_ASSOCIATION_RETAIN);
    sp_bc_copy_orig = record_copy;
    sp_bc_copy_opt_orig = record_copy_opt;
    MTLSize size = MTLSizeMake(4, 4, 1);
    MTLOrigin origin = MTLOriginMake(0, 0, 0);
    sp_bc_copy(encoder, NULL, src, 0, 16, 0, size, texture, 0, 0, origin);
    sp_bc_copy_opt(encoder, NULL, src, 0, 16, 0, size, texture, 0, 0, origin, MTLBlitOptionNone);
    if (copies) {
        fputs("Metal received a BC upload after staging allocation failed\n", stderr);
        return 1;
    }

    id nativeTexture = [NSObject new];
    sp_bc_copy(encoder, NULL, src, 0, 16, 0, size, nativeTexture, 0, 0, origin);
    sp_bc_copy_opt(encoder, NULL, src, 0, 16, 0, size, nativeTexture, 0, 0, origin, MTLBlitOptionNone);
    assert(copies == 2);
    return 0;
}

int main(void) {
    @autoreleasepool {
        SPTextureFactoryForTest *factory = [SPTextureFactoryForTest new];
        SP_BC_HOOK(SPTextureFactoryForTest.class, "newTextureWithDescriptor:", sp_bc_dev_new);
        Method newLibrary = class_getInstanceMethod(SPTextureFactoryForTest.class, @selector(newLibraryWithData:error:));
        sp_newLibraryWithData_orig = (void *)method_setImplementation(newLibrary, (IMP)sp_newLibraryWithData);

        MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                             width:8 height:8 mipmapped:NO];
        id texture = [factory newTextureWithDescriptor:descriptor];
        id library = [factory newLibraryWithData:dispatch_data_empty error:NULL];
        assert(texture && library);
        __weak id weakTexture = texture;
        __weak id weakLibrary = library;
        texture = nil;
        library = nil;
        if (weakTexture) fputs("The Metal hook retained a texture past its last owner\n", stderr);
        if (weakLibrary) fputs("The Metal hook retained a shader library past its last owner\n", stderr);
        return test_failed_staging() || weakTexture || weakLibrary;
    }
}
