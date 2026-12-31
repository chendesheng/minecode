#import "macos_bridge.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <stdlib.h>
#import <string.h>

typedef struct ViewportUniforms {
    float viewport_w;
    float viewport_h;
    float scale;
    float _pad;
} ViewportUniforms;

struct UiMacMetal {
    CAMetalLayer *layer;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> quad_pso;
    id<MTLRenderPipelineState> glyph_pso;
    id<MTLRenderPipelineState> image_pso;
    id<MTLTexture> alpha_atlas;
    id<MTLTexture> color_atlas;
    uint32_t alpha_atlas_size;
    uint32_t color_atlas_size;
    NSMutableDictionary<NSNumber *, id<MTLTexture>> *images;
};

static id<MTLRenderPipelineState> make_pipeline(
    id<MTLDevice> device,
    id<MTLLibrary> lib,
    NSString *vfn,
    NSString *ffn,
    MTLPixelFormat format
) {
    id<MTLFunction> vert = [lib newFunctionWithName:vfn];
    id<MTLFunction> frag = [lib newFunctionWithName:ffn];
    if (!vert || !frag) return nil;

    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vert;
    desc.fragmentFunction = frag;
    desc.colorAttachments[0].pixelFormat = format;
    desc.colorAttachments[0].blendingEnabled = YES;
    desc.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
    desc.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    desc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    desc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    desc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    desc.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (err) {
        NSLog(@"ui metal pipeline error (%@/%@): %@", vfn, ffn, err);
    }
    return pso;
}

static id<MTLTexture> make_atlas_texture(id<MTLDevice> device, uint32_t size, MTLPixelFormat fmt) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                    width:size
                                                                                   height:size
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeManaged;
    id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    if (tex) {
        size_t bpp = (fmt == MTLPixelFormatR8Unorm) ? 1 : 4;
        void *zero = calloc(1, (size_t)size * (size_t)size * bpp);
        if (zero) {
            [tex replaceRegion:MTLRegionMake2D(0, 0, size, size)
                   mipmapLevel:0
                     withBytes:zero
                   bytesPerRow:(NSUInteger)size * bpp];
            free(zero);
        }
    }
    return tex;
}

UiMacMetal *ui_mac_metal_create(
    void *metal_layer_ptr,
    const char *shader_source,
    size_t shader_len,
    uint32_t alpha_atlas_size,
    uint32_t color_atlas_size
) {
    @autoreleasepool {
        CAMetalLayer *layer = (__bridge CAMetalLayer *)metal_layer_ptr;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device || !layer) return NULL;

        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;

        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) return NULL;

        NSString *src = [[NSString alloc] initWithBytes:shader_source
                                                 length:shader_len
                                               encoding:NSUTF8StringEncoding];
        NSError *err = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
        if (!lib) {
            NSLog(@"ui metal shader compile error: %@", err);
            return NULL;
        }

        id<MTLRenderPipelineState> quad_pso = make_pipeline(device, lib, @"quad_vertex", @"quad_fragment", layer.pixelFormat);
        id<MTLRenderPipelineState> glyph_pso = make_pipeline(device, lib, @"glyph_vertex", @"glyph_fragment", layer.pixelFormat);
        id<MTLRenderPipelineState> image_pso = make_pipeline(device, lib, @"image_vertex", @"image_fragment", layer.pixelFormat);
        if (!quad_pso || !glyph_pso || !image_pso) return NULL;

        UiMacMetal *m = (UiMacMetal *)calloc(1, sizeof(UiMacMetal));
        if (!m) return NULL;
        m->layer = layer;
        m->device = device;
        m->queue = queue;
        m->quad_pso = quad_pso;
        m->glyph_pso = glyph_pso;
        m->image_pso = image_pso;
        m->alpha_atlas_size = alpha_atlas_size;
        m->color_atlas_size = color_atlas_size;
        m->alpha_atlas = make_atlas_texture(device, alpha_atlas_size, MTLPixelFormatR8Unorm);
        m->color_atlas = make_atlas_texture(device, color_atlas_size, MTLPixelFormatBGRA8Unorm);
        m->images = [NSMutableDictionary dictionary];
        return m;
    }
}

void ui_mac_metal_destroy(UiMacMetal *metal) {
    if (!metal) return;
    @autoreleasepool {
        [metal->images removeAllObjects];
        metal->images = nil;
        metal->alpha_atlas = nil;
        metal->color_atlas = nil;
        metal->quad_pso = nil;
        metal->glyph_pso = nil;
        metal->image_pso = nil;
        metal->queue = nil;
        metal->device = nil;
        metal->layer = nil;
        free(metal);
    }
}

void ui_mac_metal_resize(UiMacMetal *metal, uint32_t width_px, uint32_t height_px, float scale) {
    if (!metal || !metal->layer) return;
    @autoreleasepool {
        CGFloat next_scale = (CGFloat)(scale > 0.0f ? scale : 1.0f);
        CGSize next_size = CGSizeMake(
            (CGFloat)(width_px > 0 ? width_px : 1),
            (CGFloat)(height_px > 0 ? height_px : 1)
        );
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (metal->layer.contentsScale != next_scale) metal->layer.contentsScale = next_scale;
        if (!CGSizeEqualToSize(metal->layer.drawableSize, next_size)) metal->layer.drawableSize = next_size;
        [CATransaction commit];
    }
}

void ui_mac_metal_upload_atlas(
    UiMacMetal *metal,
    bool is_color,
    uint32_t x,
    uint32_t y,
    uint32_t w,
    uint32_t h,
    const uint8_t *pixels
) {
    if (!metal || !pixels || w == 0 || h == 0) return;
    @autoreleasepool {
        id<MTLTexture> tex = is_color ? metal->color_atlas : metal->alpha_atlas;
        if (!tex) return;
        size_t bpp = is_color ? 4 : 1;
        [tex replaceRegion:MTLRegionMake2D(x, y, w, h)
               mipmapLevel:0
                 withBytes:pixels
               bytesPerRow:(NSUInteger)w * bpp];
    }
}

void ui_mac_metal_clear_atlas(UiMacMetal *metal) {
    if (!metal) return;
    @autoreleasepool {
        metal->alpha_atlas = make_atlas_texture(metal->device, metal->alpha_atlas_size, MTLPixelFormatR8Unorm);
        metal->color_atlas = make_atlas_texture(metal->device, metal->color_atlas_size, MTLPixelFormatBGRA8Unorm);
    }
}

bool ui_mac_metal_upload_image(
    UiMacMetal *metal,
    uint32_t image_id,
    uint32_t width,
    uint32_t height,
    const uint8_t *rgba
) {
    if (!metal || !rgba || width == 0 || height == 0 || image_id == 0) return false;
    @autoreleasepool {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                        width:width
                                                                                       height:height
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        desc.storageMode = MTLStorageModeManaged;
        id<MTLTexture> tex = [metal->device newTextureWithDescriptor:desc];
        if (!tex) return false;
        [tex replaceRegion:MTLRegionMake2D(0, 0, width, height)
               mipmapLevel:0
                 withBytes:rgba
               bytesPerRow:(NSUInteger)width * 4];
        metal->images[@(image_id)] = tex;
        return true;
    }
}

static uint8_t *decode_png_rgba(
    const uint8_t *png_bytes,
    size_t png_len,
    uint32_t *out_w,
    uint32_t *out_h
) {
    if (!png_bytes || png_len == 0) return NULL;
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, png_bytes, png_len, NULL);
    if (!provider) return NULL;
    CGImageRef img = CGImageCreateWithPNGDataProvider(provider, NULL, true, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    if (!img) return NULL;

    size_t w = CGImageGetWidth(img);
    size_t h = CGImageGetHeight(img);
    if (w == 0 || h == 0 || w > 16384 || h > 16384) {
        CGImageRelease(img);
        return NULL;
    }

    size_t stride = w * 4;
    uint8_t *rgba = (uint8_t *)calloc(1, stride * h);
    if (!rgba) {
        CGImageRelease(img);
        return NULL;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        rgba,
        w,
        h,
        8,
        stride,
        cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(rgba);
        CGImageRelease(img);
        return NULL;
    }

    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img);
    CGContextRelease(ctx);
    CGImageRelease(img);

    // Unpremultiply so Metal's standard SourceAlpha blending matches raw RGBA images.
    size_t count = w * h;
    for (size_t i = 0; i < count; i++) {
        uint8_t *px = rgba + i * 4;
        uint8_t a = px[3];
        if (a > 0 && a < 255) {
            px[0] = (uint8_t)((uint32_t)px[0] * 255u / a);
            px[1] = (uint8_t)((uint32_t)px[1] * 255u / a);
            px[2] = (uint8_t)((uint32_t)px[2] * 255u / a);
        }
    }

    *out_w = (uint32_t)w;
    *out_h = (uint32_t)h;
    return rgba;
}

bool ui_mac_metal_upload_image_png(
    UiMacMetal *metal,
    uint32_t image_id,
    const uint8_t *png_bytes,
    size_t png_len
) {
    if (!metal || !png_bytes || png_len == 0 || image_id == 0) return false;
    @autoreleasepool {
        uint32_t w = 0, h = 0;
        uint8_t *rgba = decode_png_rgba(png_bytes, png_len, &w, &h);
        if (!rgba) return false;
        bool ok = ui_mac_metal_upload_image(metal, image_id, w, h, rgba);
        free(rgba);
        return ok;
    }
}

bool ui_mac_metal_update_image_png_region(
    UiMacMetal *metal,
    uint32_t image_id,
    uint32_t x,
    uint32_t y,
    const uint8_t *png_bytes,
    size_t png_len
) {
    if (!metal || !png_bytes || png_len == 0 || image_id == 0) return false;
    @autoreleasepool {
        id<MTLTexture> tex = metal->images[@(image_id)];
        if (!tex) {
            return (x == 0 && y == 0) ? ui_mac_metal_upload_image_png(metal, image_id, png_bytes, png_len) : false;
        }
        uint32_t w = 0, h = 0;
        uint8_t *rgba = decode_png_rgba(png_bytes, png_len, &w, &h);
        if (!rgba) return false;
        bool ok = false;
        if ((NSUInteger)x + (NSUInteger)w <= tex.width && (NSUInteger)y + (NSUInteger)h <= tex.height) {
            [tex replaceRegion:MTLRegionMake2D(x, y, w, h)
                   mipmapLevel:0
                     withBytes:rgba
                   bytesPerRow:(NSUInteger)w * 4];
            ok = true;
        }
        free(rgba);
        return ok;
    }
}

void ui_mac_metal_release_image(UiMacMetal *metal, uint32_t image_id) {
    if (!metal) return;
    @autoreleasepool {
        [metal->images removeObjectForKey:@(image_id)];
    }
}

bool ui_mac_metal_submit(
    UiMacMetal *metal,
    float viewport_w,
    float viewport_h,
    float scale,
    float clear_r,
    float clear_g,
    float clear_b,
    float clear_a,
    const UiMacQuadInstance *quads,
    size_t quad_count,
    const UiMacGlyphInstance *glyphs,
    size_t glyph_count,
    const UiMacImageInstance *images,
    size_t image_count,
    const UiMacDrawBatch *batches,
    size_t batch_count
) {
    if (!metal || !metal->layer) return false;
    @autoreleasepool {
        id<CAMetalDrawable> drawable = [metal->layer nextDrawable];
        if (!drawable) return false;

        NSUInteger draw_w = drawable.texture.width;
        NSUInteger draw_h = drawable.texture.height;
        if (draw_w == 0 || draw_h == 0) return false;

        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(clear_r, clear_g, clear_b, clear_a);

        id<MTLCommandBuffer> cmd = [metal->queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:pass];

        ViewportUniforms uniforms = {
            .viewport_w = (viewport_w > 0.0f) ? viewport_w : 1.0f,
            .viewport_h = (viewport_h > 0.0f) ? viewport_h : 1.0f,
            .scale = (scale > 0.0f) ? scale : 1.0f,
            ._pad = 0.0f,
        };

        id<MTLBuffer> quad_buf = (quad_count > 0 && quads)
            ? [metal->device newBufferWithBytes:quads length:quad_count * sizeof(UiMacQuadInstance) options:MTLResourceStorageModeShared]
            : nil;
        id<MTLBuffer> glyph_buf = (glyph_count > 0 && glyphs)
            ? [metal->device newBufferWithBytes:glyphs length:glyph_count * sizeof(UiMacGlyphInstance) options:MTLResourceStorageModeShared]
            : nil;
        id<MTLBuffer> image_buf = (image_count > 0 && images)
            ? [metal->device newBufferWithBytes:images length:image_count * sizeof(UiMacImageInstance) options:MTLResourceStorageModeShared]
            : nil;

        [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];

        for (size_t i = 0; i < batch_count; i++) {
            UiMacDrawBatch b = batches[i];
            if (b.count == 0) continue;

            NSUInteger sx = (b.scissor_x < draw_w) ? b.scissor_x : draw_w;
            NSUInteger sy = (b.scissor_y < draw_h) ? b.scissor_y : draw_h;
            NSUInteger sw = (sx + b.scissor_w <= draw_w) ? b.scissor_w : (draw_w - sx);
            NSUInteger sh = (sy + b.scissor_h <= draw_h) ? b.scissor_h : (draw_h - sy);
            if (sw == 0 || sh == 0) continue;

            MTLScissorRect scissor = { sx, sy, sw, sh };
            [enc setScissorRect:scissor];

            if (b.kind == UI_MAC_BATCH_QUADS && quad_buf) {
                [enc setRenderPipelineState:metal->quad_pso];
                [enc setVertexBuffer:quad_buf offset:(NSUInteger)b.offset * sizeof(UiMacQuadInstance) atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:b.count];
            } else if (b.kind == UI_MAC_BATCH_GLYPHS && glyph_buf) {
                [enc setRenderPipelineState:metal->glyph_pso];
                [enc setVertexBuffer:glyph_buf offset:(NSUInteger)b.offset * sizeof(UiMacGlyphInstance) atIndex:1];
                [enc setFragmentTexture:metal->alpha_atlas atIndex:0];
                [enc setFragmentTexture:metal->color_atlas atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:b.count];
            } else if (b.kind == UI_MAC_BATCH_IMAGE && image_buf) {
                id<MTLTexture> tex = metal->images[@(b.image_id)];
                if (!tex) continue;
                [enc setRenderPipelineState:metal->image_pso];
                [enc setVertexBuffer:image_buf offset:(NSUInteger)b.offset * sizeof(UiMacImageInstance) atIndex:1];
                [enc setFragmentTexture:tex atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:b.count];
            }
        }

        [enc endEncoding];
        if (metal->layer.presentsWithTransaction) {
            [cmd commit];
            [cmd waitUntilScheduled];
            [drawable present];
        } else {
            [cmd presentDrawable:drawable];
            [cmd commit];
        }
        return true;
    }
}
