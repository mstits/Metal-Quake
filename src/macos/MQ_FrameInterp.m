/**
 * @file MQ_FrameInterp.m
 * @brief MetalFX Frame Interpolation shim.
 *
 * The vendored metal-cpp on disk doesn't carry MTLFXFrameInterpolator
 * headers, so vid_metal.cpp (C++) can't directly construct one. This
 * shim imports the real MetalFX ObjC headers and exposes a small C
 * API that the renderer calls through.
 *
 * The renderer encodes an intermediate RT image for profiling. Only the
 * original rendered frames are presented and counted in FPS measurements.
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
#import <MetalFX/MetalFX.h>
#define MQ_FI_AVAILABLE 1
#else
#define MQ_FI_AVAILABLE 0
#endif

extern void Con_Printf(const char *fmt, ...);

void* MQ_FI_Create(void *devicePtr, int width, int height, unsigned long pixelFormat) {
#if MQ_FI_AVAILABLE
    if (@available(macOS 15.0, *)) {
        id<MTLDevice> device = (__bridge id<MTLDevice>)devicePtr;
        MTLFXFrameInterpolatorDescriptor *desc = [[MTLFXFrameInterpolatorDescriptor alloc] init];
        desc.inputWidth  = (NSUInteger)width;
        desc.inputHeight = (NSUInteger)height;
        desc.outputWidth  = (NSUInteger)width;
        desc.outputHeight = (NSUInteger)height;
        desc.colorTextureFormat  = (MTLPixelFormat)pixelFormat;
        desc.outputTextureFormat = (MTLPixelFormat)pixelFormat;
        desc.depthTextureFormat  = MTLPixelFormatR32Float;
        desc.motionTextureFormat = MTLPixelFormatRG16Float;
        id<MTLFXFrameInterpolator> interp = [desc newFrameInterpolatorWithDevice:device];
        if (!interp) {
            Con_Printf("MetalFX: newFrameInterpolator returned nil\n");
            return NULL;
        }
        Con_Printf("MetalFX: Frame Interpolator created (%dx%d)\n", width, height);
        return (__bridge_retained void *)interp;
    }
#endif
    (void)devicePtr; (void)width; (void)height; (void)pixelFormat;
    return NULL;
}

void MQ_FI_Release(void *interpPtr) {
#if MQ_FI_AVAILABLE
    if (!interpPtr) return;
    if (@available(macOS 15.0, *)) {
        // Transfer ownership back to ARC for release.
        id<MTLFXFrameInterpolator> interp = (__bridge_transfer id<MTLFXFrameInterpolator>)interpPtr;
        interp = nil;
        (void)interp;
    }
#else
    (void)interpPtr;
#endif
}

int MQ_FI_Encode(void *interpPtr, void *cmdBufPtr,
                 void *currentColorPtr, void *prevColorPtr,
                 void *motionPtr, void *depthPtr,
                 void *outputPtr, float timeStepInSeconds, int resetHistory) {
#if MQ_FI_AVAILABLE
    if (!interpPtr || !cmdBufPtr) return -1;
    if (@available(macOS 15.0, *)) {
        id<MTLFXFrameInterpolator> interp = (__bridge id<MTLFXFrameInterpolator>)interpPtr;
        id<MTLCommandBuffer>      cmdBuf = (__bridge id<MTLCommandBuffer>)cmdBufPtr;
        interp.colorTexture        = (__bridge id<MTLTexture>)currentColorPtr;
        interp.prevColorTexture    = (__bridge id<MTLTexture>)prevColorPtr;
        interp.motionTexture       = (__bridge id<MTLTexture>)motionPtr;
        interp.depthTexture        = (__bridge id<MTLTexture>)depthPtr;
        interp.outputTexture       = (__bridge id<MTLTexture>)outputPtr;
        interp.motionVectorScaleX  = 1.0f;
        interp.motionVectorScaleY  = 1.0f;
        interp.shouldResetHistory = resetHistory != 0;
        interp.nearPlane = 0.1f;
        interp.farPlane = 100000.f;
        interp.fieldOfView = 90.f;
        interp.aspectRatio = (float)interp.colorTexture.width / interp.colorTexture.height;
        interp.deltaTime            = timeStepInSeconds;
        [interp encodeToCommandBuffer:cmdBuf];
        return 0;
    }
#endif
    (void)interpPtr; (void)cmdBufPtr;
    (void)currentColorPtr; (void)prevColorPtr;
    (void)motionPtr; (void)depthPtr;
    (void)outputPtr; (void)timeStepInSeconds; (void)resetHistory;
    return -1;
}

int MQ_FI_IsAvailable(void) {
#if MQ_FI_AVAILABLE
    if (@available(macOS 15.0, *)) return 1;
#endif
    return 0;
}
