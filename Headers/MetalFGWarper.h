#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <simd/simd.h>
#import "ShaderTypes.h"

NS_ASSUME_NONNULL_BEGIN

// GPU execution time of MetalFG's own command buffers since the last call (thermal diagnostics).
// "synth" = cache copy + motion estimation + S_{N-0.5} warp; "native" = Ground Truth N blit.
typedef struct {
    double synthAvgMs, synthMaxMs;
    double nativeAvgMs, nativeMaxMs;
    unsigned synthCount, nativeCount;
    // Per-pass breakdown of S (GPU execution time of each pass's own command buffer)
    double cacheAvgMs, motionAvgMs, warpAvgMs;
} MetalFGGpuStats;

typedef NS_ENUM(int, MetalFGGpuStatsConsumer) {
    MetalFGGpuStatsConsumerHUD = 0,
    MetalFGGpuStatsConsumerGuard = 1,
};
#define kMetalFGGpuStatsConsumerCount 2

#ifdef __cplusplus
extern "C" {
#endif
extern const char kMetalFGIsSyntheticKey;
void MetalFGConsumeGpuStats(MetalFGGpuStats *outStats, MetalFGGpuStatsConsumer consumer);
#ifdef __cplusplus
}
#endif

@interface MetalFGWarper : NSObject

@property (nonatomic, readonly) id<MTLDevice> device;
@property (nonatomic, readonly) MTLPixelFormat pixelFormat;
@property (nonatomic, readonly) BOOL isReady;

// Dynamic tuning parameters
@property (nonatomic, assign) float motionScale;             // Default 0.45 (timeOffsetFactor)
@property (nonatomic, assign) float disocclusionThreshold;   // Default 0.20 (color distance cutoff)
@property (nonatomic, assign) float uiSensitivity;           // Default 0.035 (static UI threshold)
@property (nonatomic, assign) float motionDeadzone;          // Default 0.0004 (velocity cutoff)
@property (nonatomic, assign) BOOL debugTintEnabled;
// Thermal Guard: lighter S_{N-0.5} warp (no sharpening / per-pixel edge re-search) while the GPU is saturated
@property (atomic, assign) BOOL liteMode;

// Lifecycle
- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                            pixelFormat:(MTLPixelFormat)pixelFormat;

// Capture the game's rendered frame into double-buffered cache and dispatch BME
- (void)captureBaseTexture:(id<MTLTexture>)sourceTexture
             withTimestamp:(CFTimeInterval)timestamp
             touchVelocity:(simd_float2)touchVelocity;

// Render and present synthetic motion-interpolated frame into target drawable
- (BOOL)renderSyntheticFrameToDrawable:(id<CAMetalDrawable>)targetDrawable
                        targetTimeHint:(CFTimeInterval)targetTimeHint;

// Unified 1:1 Phase-Locked Pipeline: capture, estimate motion, warp, and present in a single command buffer
- (BOOL)synthesizeAndPresentWithSourceTexture:(id<MTLTexture>)sourceTexture
                                        layer:(CAMetalLayer *)layer
                                touchVelocity:(simd_float2)touchVelocity;

// Option 3: Full 1-Frame Latency True Interpolation Pipeline (v2.0.0)
- (BOOL)processAndInterpolateNativeDrawable:(id<CAMetalDrawable>)drawable;
- (BOOL)presentCachedNativeFrameToDrawable:(id<CAMetalDrawable>)targetDrawable;

// Same as above, but report/require the serial of the cached Ground Truth frame.
// presentCachedNativeFrameWithSerial: returns NO (presents nothing) if a newer frame has been processed.
- (BOOL)processAndInterpolateNativeDrawable:(id<CAMetalDrawable>)drawable frameSerial:(nullable uint64_t *)outSerial;
- (BOOL)presentCachedNativeFrameWithSerial:(uint64_t)serial toDrawable:(id<CAMetalDrawable>)targetDrawable;

// Output-layer pipeline: caches sourceTexture as Ground Truth N, renders S_{N-0.5} (or N itself when
// there is no previous frame) into outputDrawable and presents it. outputDrawable must match
// sourceTexture's size and pixel format. Returns YES if a synthetic frame was produced.
- (BOOL)processSourceTexture:(id<MTLTexture>)sourceTexture
              outputDrawable:(id<CAMetalDrawable>)outputDrawable
                 frameSerial:(nullable uint64_t *)outSerial;

// Catch-up path: caches sourceTexture as Ground Truth N (so the next S_{N+0.5} can use it) without
// running motion estimation or the warp. Pair with presentCachedNativeFrameWithSerial: to show N.
- (BOOL)cacheSourceTexture:(id<MTLTexture>)sourceTexture
               frameSerial:(nullable uint64_t *)outSerial;

// Reset history (e.g. after irregular stall/hitch)
- (void)resetFrameHistory;

// Check if a synthetic frame is currently processing on GPU
- (BOOL)isGpuBusy;

@end

NS_ASSUME_NONNULL_END
