#import "../Headers/MetalFGSynchronizer.h"
#import "../Headers/MetalFGOverlay.h"
#import "../Headers/TouchTracker.h"
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import <objc/runtime.h>
#import <atomic>

volatile NSInteger MetalFGSystemMaxFPS = 0; // C linkage comes from the declaration in MetalFGSynchronizer.h

static NSString *MFGThermalStateName(NSProcessInfoThermalState state) {
    switch (state) {
        case NSProcessInfoThermalStateNominal: return @"Nominal";
        case NSProcessInfoThermalStateFair: return @"Fair";
        case NSProcessInfoThermalStateSerious: return @"Serious";
        case NSProcessInfoThermalStateCritical: return @"Critical";
    }
    return @"?";
}

// MetalFG-owned output layer, attached as a sublayer on top of the game's CAMetalLayer.
// S and N are presented into this layer's own swapchain, so the game's 3-drawable swapchain
// is only used for rendering. ("Overlay" in the class name makes the Tweak.xm hooks ignore it.)
@interface MetalFGOverlayMetalLayer : CAMetalLayer
@end

@implementation MetalFGOverlayMetalLayer
- (id<CAAction>)actionForKey:(NSString *)event {
    return (id<CAAction>)[NSNull null];
}
@end

@interface MetalFGSynchronizer () {
    NSThread *_syncThread;
    CADisplayLink *_displayLink;
    BOOL _shouldStopThread;
    
    CFTimeInterval _lastNativeFrameTime;
    os_unfair_lock _syncLock;
    
    // Performance statistics
    uint64_t _nativeFrameCount;
    uint64_t _syntheticFrameCount;
    CFTimeInterval _lastStatsLogTime;
    
    BOOL _isBackgrounded;
    BOOL _hasInjectedForCurrentNativeFrame;
    CFTimeInterval _smoothedNativeInterval;
    
    // Serial queue that encodes/presents S_{N-0.5} and Ground Truth Frame N into the output layer
    dispatch_queue_t _presentQueue;
    std::atomic<int> _queuedGameFrames;
    
    // Guarded by _syncLock
    MetalFGOverlayMetalLayer *_outputLayer;
    __weak CAMetalLayer *_outputHostLayer;
    BOOL _outputAttachPending;
    
    // Thermal research diagnostics, reset every 1s HUD window. Guarded by _syncLock.
    double _diagWaitMaxMs;       // Longest block inside [outputLayer nextDrawable]
    double _diagLagMaxMs;        // Longest "game frame done -> present queue starts on it"
    unsigned _diagSkippedN;      // Catch-up frames (S skipped, only Ground Truth N shown)
    double _diagGameGapMaxMs;    // Longest gap between two game frames
    unsigned _diagGameHitches;   // Game frame gaps > 20ms
    // Display link only (sync thread, no lock)
    double _diagTickPeriodSum;
    unsigned _diagTickCount;
    CFTimeInterval _sessionStartTime;
    
    // Thermal Guard window counters, reset every 250ms evaluation. Guarded by _syncLock.
    unsigned _govFrames;
    unsigned _govHitches;
    unsigned _govCatchUps;
    double _govWaitMaxMs;
    // Thermal Guard governor state (sync thread only)
    CFTimeInterval _govLastEval;
    CFTimeInterval _govCleanSince;     // Start of the current run of clean windows (0 = none)
    CFTimeInterval _govLastFullEnter;  // When we last went Lite -> Full
    double _govHoldSec;                // Clean time required before Lite -> Full (backs off 3s .. 30s)
    unsigned _govWeakStreak;           // Consecutive windows with weak pressure evidence
    BOOL _govLite;
}

@end

@implementation MetalFGSynchronizer

+ (instancetype)sharedSynchronizer {
    static MetalFGSynchronizer *sShared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sShared = [[MetalFGSynchronizer alloc] init];
    });
    return sShared;
}

static NSString * const kRootlessPrefsPath = @"/var/jb/var/mobile/Library/Preferences/com.dnullptr.metalfg.plist";
static NSString * const kStandardPrefsPath = @"/var/mobile/Library/Preferences/com.dnullptr.metalfg.plist";
static NSString * const kCurrentPrefsSchema = @"2.3.0";

- (NSString *)preferencesFilePath {
    if ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) {
        return kRootlessPrefsPath;
    }
    return kStandardPrefsPath;
}

- (void)loadPreferences {
    NSString *path = [self preferencesFilePath];
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
    NSString *savedSchema = dict ? dict[@"prefsVersion"] : nil;
    
    if (dict && [savedSchema isEqualToString:kCurrentPrefsSchema]) {
        _isEnabled = (dict[@"isEnabled"] != nil) ? [dict[@"isEnabled"] boolValue] : YES;
        _currentPreset = (dict[@"currentPreset"] != nil) ? [dict[@"currentPreset"] integerValue] : 1;
        _motionScale = (dict[@"motionScale"] != nil) ? [dict[@"motionScale"] floatValue] : 0.50f;
        _disocclusionThreshold = (dict[@"disocclusionThreshold"] != nil) ? [dict[@"disocclusionThreshold"] floatValue] : 0.18f;
        _uiSensitivity = (dict[@"uiSensitivity"] != nil) ? [dict[@"uiSensitivity"] floatValue] : 0.035f;
        _motionDeadzone = (dict[@"motionDeadzone"] != nil) ? [dict[@"motionDeadzone"] floatValue] : 0.0003f;
        _debugTint = (dict[@"debugTint"] != nil) ? [dict[@"debugTint"] boolValue] : NO;
        _thermalGuard = (dict[@"thermalGuard"] != nil) ? [dict[@"thermalGuard"] boolValue] : YES;
    } else {
        // Initialize clean v2.3.0 defaults (True 50% Midpoint Interpolation)
        _isEnabled = (dict && dict[@"isEnabled"] != nil) ? [dict[@"isEnabled"] boolValue] : YES;
        _currentPreset = 1; // Balanced (True 50% Midpoint)
        _motionScale = 0.50f;
        _disocclusionThreshold = 0.18f;
        _uiSensitivity = 0.035f;
        _motionDeadzone = 0.0003f;
        _debugTint = (dict && dict[@"debugTint"] != nil) ? [dict[@"debugTint"] boolValue] : NO;
        _thermalGuard = (dict && dict[@"thermalGuard"] != nil) ? [dict[@"thermalGuard"] boolValue] : YES;
        [self savePreferences];
    }
}

- (void)savePreferences {
    NSString *path = [self preferencesFilePath];
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"prefsVersion"] = kCurrentPrefsSchema;
    dict[@"isEnabled"] = @(_isEnabled);
    dict[@"currentPreset"] = @(_currentPreset);
    dict[@"motionScale"] = @(_motionScale);
    dict[@"disocclusionThreshold"] = @(_disocclusionThreshold);
    dict[@"uiSensitivity"] = @(_uiSensitivity);
    dict[@"motionDeadzone"] = @(_motionDeadzone);
    dict[@"debugTint"] = @(_debugTint);
    dict[@"thermalGuard"] = @(_thermalGuard);
    [dict writeToFile:path atomically:YES];
}

- (void)applyPreset:(NSInteger)presetIndex {
    _currentPreset = presetIndex;
    switch (presetIndex) {
        case 0: // Crisp (True 50% Midpoint + tight disocclusion cutoff for zero ghosting)
            self.motionScale = 0.50f;
            self.disocclusionThreshold = 0.14f;
            self.uiSensitivity = 0.038f;
            self.motionDeadzone = 0.0004f;
            break;
        case 1: // Balanced (True 50% Midpoint + SMFG Round 53 head/silhouette occlusion guard)
            self.motionScale = 0.50f;
            self.disocclusionThreshold = 0.18f;
            self.uiSensitivity = 0.035f;
            self.motionDeadzone = 0.0003f;
            break;
        case 2: // Ultra Smooth (True 50% Midpoint + wide bilateral fluid blend)
            self.motionScale = 0.50f;
            self.disocclusionThreshold = 0.24f;
            self.uiSensitivity = 0.028f;
            self.motionDeadzone = 0.0002f;
            break;
        default:
            break;
    }
    [self savePreferences];
}

- (void)setMotionScale:(float)motionScale {
    _motionScale = motionScale;
    os_unfair_lock_lock(&_syncLock);
    if (_warper) {
        _warper.motionScale = motionScale;
    }
    os_unfair_lock_unlock(&_syncLock);
}

- (void)setDisocclusionThreshold:(float)disocclusionThreshold {
    _disocclusionThreshold = disocclusionThreshold;
    os_unfair_lock_lock(&_syncLock);
    if (_warper) {
        _warper.disocclusionThreshold = disocclusionThreshold;
    }
    os_unfair_lock_unlock(&_syncLock);
}

- (void)setUiSensitivity:(float)uiSensitivity {
    _uiSensitivity = uiSensitivity;
    os_unfair_lock_lock(&_syncLock);
    if (_warper) {
        _warper.uiSensitivity = uiSensitivity;
    }
    os_unfair_lock_unlock(&_syncLock);
}

- (void)setMotionDeadzone:(float)motionDeadzone {
    _motionDeadzone = motionDeadzone;
    os_unfair_lock_lock(&_syncLock);
    if (_warper) {
        _warper.motionDeadzone = motionDeadzone;
    }
    os_unfair_lock_unlock(&_syncLock);
}

- (void)setDebugTint:(BOOL)debugTint {
    _debugTint = debugTint;
    os_unfair_lock_lock(&_syncLock);
    if (_warper) {
        _warper.debugTintEnabled = debugTint;
    }
    os_unfair_lock_unlock(&_syncLock);
    [self savePreferences];
}

// The governor itself runs on the sync thread and drops back to Full on its next tick when this is off.
- (void)setThermalGuard:(BOOL)thermalGuard {
    _thermalGuard = thermalGuard;
    [self savePreferences];
}

- (void)setIsEnabled:(BOOL)isEnabled {
    _isEnabled = isEnabled;
    if (!isEnabled) {
        // The game presents to its own layer again; drop ours so it can't cover it with a stale frame
        [self detachOutputLayer];
    }
    [self savePreferences];
}

#pragma mark - Output Layer

- (void)detachOutputLayer {
    dispatch_async(dispatch_get_main_queue(), ^{
        os_unfair_lock_lock(&self->_syncLock);
        MetalFGOverlayMetalLayer *layer = self->_outputLayer;
        self->_outputLayer = nil;
        self->_outputHostLayer = nil;
        os_unfair_lock_unlock(&self->_syncLock);
        
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [layer removeFromSuperlayer];
        [CATransaction commit];
    });
}

// Called on _presentQueue. Returns the ready output layer for gameLayer, or nil while it is
// being (re)attached on the main thread.
- (nullable CAMetalLayer *)outputLayerForGameLayer:(CAMetalLayer *)gameLayer sourceTexture:(id<MTLTexture>)source {
    if (!gameLayer || !source) return nil;
    
    os_unfair_lock_lock(&_syncLock);
    MetalFGOverlayMetalLayer *layer = _outputLayer;
    CAMetalLayer *host = _outputHostLayer;
    BOOL attachPending = _outputAttachPending;
    os_unfair_lock_unlock(&_syncLock);
    
    if (layer && host == gameLayer && layer.pixelFormat == source.pixelFormat) {
        CGSize sourceSize = CGSizeMake(source.width, source.height);
        if (!CGSizeEqualToSize(layer.drawableSize, sourceSize)) {
            layer.drawableSize = sourceSize;
        }
        if (!CGRectEqualToRect(layer.frame, gameLayer.bounds) || layer.contentsScale != gameLayer.contentsScale) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                layer.frame = gameLayer.bounds;
                layer.contentsScale = gameLayer.contentsScale;
                layer.contentsGravity = gameLayer.contentsGravity;
                [CATransaction commit];
            });
        }
        return layer;
    }
    
    if (attachPending) return nil;
    
    os_unfair_lock_lock(&_syncLock);
    _outputAttachPending = YES;
    os_unfair_lock_unlock(&_syncLock);
    
    MTLPixelFormat pixelFormat = source.pixelFormat;
    CGSize drawableSize = CGSizeMake(source.width, source.height);
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        
        os_unfair_lock_lock(&self->_syncLock);
        MetalFGOverlayMetalLayer *oldLayer = self->_outputLayer;
        self->_outputLayer = nil;
        self->_outputHostLayer = nil;
        os_unfair_lock_unlock(&self->_syncLock);
        [oldLayer removeFromSuperlayer];
        
        MetalFGOverlayMetalLayer *newLayer = nil;
        if (self->_isEnabled) {
            newLayer = [MetalFGOverlayMetalLayer layer];
            newLayer.device = gameLayer.device;
            newLayer.pixelFormat = pixelFormat;
            newLayer.framebufferOnly = NO;
            newLayer.maximumDrawableCount = 3;
            newLayer.allowsNextDrawableTimeout = YES;
            if (@available(iOS 16.0, *)) {
                newLayer.colorspace = gameLayer.colorspace;
                newLayer.wantsExtendedDynamicRangeContent = gameLayer.wantsExtendedDynamicRangeContent;
            }
            newLayer.opaque = YES;
            newLayer.contentsScale = gameLayer.contentsScale;
            newLayer.contentsGravity = gameLayer.contentsGravity;
            newLayer.frame = gameLayer.bounds;
            newLayer.drawableSize = drawableSize;
            // A fresh layer has no contents (transparent), so the game layer stays visible until our first present
            [gameLayer addSublayer:newLayer];
        }
        [CATransaction commit];
        
        os_unfair_lock_lock(&self->_syncLock);
        self->_outputLayer = newLayer;
        self->_outputHostLayer = newLayer ? gameLayer : nil;
        self->_outputAttachPending = NO;
        os_unfair_lock_unlock(&self->_syncLock);
        
        if (newLayer) {
            NSLog(@"[MetalFG] Attached output layer %.0fx%.0f on game layer %@", drawableSize.width, drawableSize.height, gameLayer);
        }
    });
    return nil;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _syncLock = OS_UNFAIR_LOCK_INIT;
        _lastNativeFrameTime = 0.0;
        _shouldStopThread = NO;
        _isBackgrounded = NO;
        _hasInjectedForCurrentNativeFrame = NO;
        _queuedGameFrames = 0;
        _outputAttachPending = NO;
        _presentQueue = dispatch_queue_create("com.metalfg.nativePresent",
                                              dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _smoothedNativeInterval = 1.0 / 60.0;
        _nativeFrameCount = 0;
        _syntheticFrameCount = 0;
        _lastStatsLogTime = CACurrentMediaTime();
        _sessionStartTime = _lastStatsLogTime;
        _debugTint = NO;
        
        [self loadPreferences];
        
        // Listen to app lifecycle events to avoid GPU crashes in background
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidEnterBackground)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleThermalStateChange)
                                                     name:NSProcessInfoThermalStateDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)handleThermalStateChange {
    CFTimeInterval elapsed = CACurrentMediaTime() - _sessionStartTime;
    NSLog(@"[MetalFG][Thermal] State -> %@ at %d:%02d (system max %ld FPS, FG %@)",
          MFGThermalStateName([NSProcessInfo processInfo].thermalState),
          (int)(elapsed / 60.0), (int)fmod(elapsed, 60.0),
          (long)MetalFGSystemMaxFPS, _isEnabled ? @"ON" : @"OFF");
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)handleAppDidEnterBackground {
    os_unfair_lock_lock(&_syncLock);
    _isBackgrounded = YES;
    if (_displayLink) {
        _displayLink.paused = YES;
    }
    os_unfair_lock_unlock(&_syncLock);
    
    [[MetalFGTouchTracker sharedTracker] reset];
    NSLog(@"[MetalFG] Application entered background. Suspended frame synchronizer.");
}

- (void)handleAppDidBecomeActive {
    os_unfair_lock_lock(&_syncLock);
    _isBackgrounded = NO;
    if (_displayLink) {
        _displayLink.paused = NO;
    }
    _lastNativeFrameTime = CACurrentMediaTime();
    os_unfair_lock_unlock(&_syncLock);
    
    [[MetalFGOverlay sharedOverlay] show];
    NSLog(@"[MetalFG] Application became active. Resumed frame synchronizer.");
}

- (void)startSynchronizerWithLayer:(CAMetalLayer *)layer
                            device:(id<MTLDevice>)device
                       pixelFormat:(MTLPixelFormat)pixelFormat {
    os_unfair_lock_lock(&_syncLock);
    
    _activeLayer = layer;
    
    // Recreate warper if device or pixelFormat changed
    if (!_warper || _warper.device != device || _warper.pixelFormat != pixelFormat) {
        _warper = [[MetalFGWarper alloc] initWithDevice:device pixelFormat:pixelFormat];
        _warper.debugTintEnabled = _debugTint;
        _warper.motionScale = _motionScale;
        _warper.disocclusionThreshold = _disocclusionThreshold;
        _warper.uiSensitivity = _uiSensitivity;
        _warper.motionDeadzone = _motionDeadzone;
    }
    
    if (!_syncThread || !_syncThread.isExecuting) {
        _shouldStopThread = NO;
        _syncThread = [[NSThread alloc] initWithTarget:self selector:@selector(syncThreadEntryPoint) object:nil];
        _syncThread.name = @"com.metalfg.synchronizer";
        _syncThread.qualityOfService = NSQualityOfServiceUserInteractive;
        [_syncThread start];
    }
    
    os_unfair_lock_unlock(&_syncLock);
    
    // Show on-screen status overlay
    [[MetalFGOverlay sharedOverlay] show];
    NSLog(@"[MetalFG] Synchronizer started on dedicated 120Hz display link thread.");
}

- (void)stopSynchronizer {
    os_unfair_lock_lock(&_syncLock);
    _shouldStopThread = YES;
    [_displayLink invalidate];
    _displayLink = nil;
    os_unfair_lock_unlock(&_syncLock);
    
    [self detachOutputLayer];
    [[MetalFGTouchTracker sharedTracker] reset];
    NSLog(@"[MetalFG] Synchronizer stopped.");
}

- (void)syncThreadEntryPoint {
    @autoreleasepool {
        NSRunLoop *currentRunLoop = [NSRunLoop currentRunLoop];
        
        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayTick:)];
        
        // Target 120Hz ProMotion display refresh rate on iOS 15+
        if (@available(iOS 15.0, *)) {
            _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, 120.0f, 120.0f);
        }
        _displayLink.preferredFramesPerSecond = 120;
        
        [_displayLink addToRunLoop:currentRunLoop forMode:NSRunLoopCommonModes];
        
        while (!_shouldStopThread) {
            @autoreleasepool {
                [currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
            }
        }
    }
}

- (void)notifyNativeFrameRendered:(id<CAMetalDrawable>)drawable {
    if (_isBackgrounded || !drawable) return;
    
    id<MTLTexture> texture = drawable.texture;
    if (!texture || texture.width < 250 || texture.height < 150) {
        return;
    }
    
    CFTimeInterval now = CACurrentMediaTime();
    
    os_unfair_lock_lock(&_syncLock);
    CFTimeInterval interval = now - _lastNativeFrameTime;
    BOOL isMajorStall = (interval > 0.125); // Only reset across true >125ms pauses/loading hitches
    if (interval > 0.005 && interval < 0.200) {
        CFTimeInterval irregularThreshold = MAX(2.5 * _smoothedNativeInterval, _smoothedNativeInterval + 0.025);
        if (_smoothedNativeInterval > 0.005 && interval > irregularThreshold) {
            // SMFG 1.3: Update EMA slowly on hitches/stutters (lf_fg_pace.inl)
            _smoothedNativeInterval = _smoothedNativeInterval * 0.96 + interval * 0.04;
        } else {
            _smoothedNativeInterval = _smoothedNativeInterval * 0.85 + interval * 0.15;
        }
    }
    _lastNativeFrameTime = now;
    _nativeFrameCount++;
    if (interval > 0.005 && interval < 0.200) {
        double gapMs = interval * 1000.0;
        if (gapMs > _diagGameGapMaxMs) _diagGameGapMaxMs = gapMs;
        if (gapMs > 20.0) {
            _diagGameHitches++;
        }
        // Guard hitches are relative to the game's own cadence so 30/40/45fps-capped games don't look pressured
        if (gapMs > MAX(20.0, 1.5 * _smoothedNativeInterval * 1000.0)) {
            _govHitches++;
        }
    }
    _govFrames++;
    if (drawable.layer && drawable.layer != _activeLayer) {
        _activeLayer = drawable.layer;
    }
    MetalFGWarper *currentWarper = _warper;
    BOOL enabled = _isEnabled;
    os_unfair_lock_unlock(&_syncLock);
    
    if (enabled && currentWarper) {
        // Option 3: Full 1-Frame Latency True Interpolation Model (LSFG / DLSS 3), MetalFG-owned swapchain:
        // 1. Warper saves Ground Truth Frame N into double-buffered cache.
        // 2. Warper computes coarse-to-fine motion field between Frame N-1 and Frame N.
        // 3. S_{N-0.5} is rendered into our output layer and presented with afterMinimumDuration.
        // 4. Ground Truth Frame N follows immediately into the output layer; afterMinimumDuration
        //    keeps S_{N-0.5} on screen for a full 120Hz refresh first.
        // The game's drawable is never presented: it is only read, then returned to the game's swapchain.
        _queuedGameFrames.fetch_add(1);
        dispatch_async(_presentQueue, ^{
            @autoreleasepool {
                double lagMs = (CACurrentMediaTime() - now) * 1000.0;
                // SMFG 1.3 Major Stall Guard: Reset frame history only across true >125ms pauses/scene cuts
                // (done on the present queue so it stays ordered with frames already queued)
                if (isMajorStall) {
                    [currentWarper resetFrameHistory];
                }
                // A newer game frame is already waiting: present only this frame's cheap Ground Truth N
                // (no motion estimation / warp) so latency can't build up and the GPU gets room back
                BOOL catchUp = (self->_queuedGameFrames.fetch_sub(1) - 1) > 0;
                
                os_unfair_lock_lock(&self->_syncLock);
                if (lagMs > self->_diagLagMaxMs) self->_diagLagMaxMs = lagMs;
                if (catchUp) {
                    self->_diagSkippedN++;
                    self->_govCatchUps++;
                }
                os_unfair_lock_unlock(&self->_syncLock);
                
                [self presentGameDrawable:drawable warper:currentWarper catchUp:catchUp];
            }
        });
    }
}

// Runs on _presentQueue inside an autorelease pool (nextDrawable returns autoreleased drawables;
// GCD drains its own pools at undefined times, which would starve the swapchain).
- (void)presentGameDrawable:(id<CAMetalDrawable>)gameDrawable warper:(MetalFGWarper *)warper catchUp:(BOOL)catchUp {
    if (_isBackgrounded) return;
    
    id<MTLTexture> source = gameDrawable.texture;
    CAMetalLayer *gameLayer = gameDrawable.layer;
    CAMetalLayer *outputLayer = _isEnabled ? [self outputLayerForGameLayer:gameLayer sourceTexture:source] : nil;
    if (!outputLayer) {
        // Output layer not attached yet (or FG just turned off): show the game frame untouched
        objc_setAssociatedObject(gameDrawable, &kMetalFGIsSyntheticKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [gameDrawable present];
        return;
    }
    
    CFTimeInterval waitStart = CACurrentMediaTime();
    id<CAMetalDrawable> synthDrawable = [outputLayer nextDrawable];
    [self recordDrawableWaitSince:waitStart];
    if (!synthDrawable) return;
    
    if (catchUp) {
        // Behind the game: skip the expensive S_{N-0.5} and show Ground Truth N with a single blit.
        // Motion stays evenly spaced (N-1 -> N -> S_{N+0.5}) and N becomes the next warp's base frame.
        uint64_t cachedSerial = 0;
        if ([warper cacheSourceTexture:source frameSerial:&cachedSerial]) {
            [warper presentCachedNativeFrameWithSerial:cachedSerial toDrawable:synthDrawable];
        }
        return;
    }
    
    uint64_t frameSerial = 0;
    BOOL didInterpolate = [warper processSourceTexture:source outputDrawable:synthDrawable frameSerial:&frameSerial];
    if (!didInterpolate) return; // First frame: Ground Truth was shown directly
    
    os_unfair_lock_lock(&_syncLock);
    _syntheticFrameCount++;
    os_unfair_lock_unlock(&_syncLock);
    
    waitStart = CACurrentMediaTime();
    id<CAMetalDrawable> nativeDrawable = [outputLayer nextDrawable];
    [self recordDrawableWaitSince:waitStart];
    if (!nativeDrawable) return;
    [warper presentCachedNativeFrameWithSerial:frameSerial toDrawable:nativeDrawable];
}

- (void)recordDrawableWaitSince:(CFTimeInterval)start {
    double ms = (CACurrentMediaTime() - start) * 1000.0;
    os_unfair_lock_lock(&_syncLock);
    if (ms > _diagWaitMaxMs) _diagWaitMaxMs = ms;
    if (ms > _govWaitMaxMs) _govWaitMaxMs = ms;
    os_unfair_lock_unlock(&_syncLock);
}

- (void)notifyNativeFramePresented:(id<MTLTexture>)texture
                             layer:(nullable CAMetalLayer *)layer
                       atTimestamp:(CFTimeInterval)timestamp {
    if (_isBackgrounded || !texture) return;
    
    if (texture.width < 250 || texture.height < 150) {
        return;
    }
    
    os_unfair_lock_lock(&_syncLock);
    _lastNativeFrameTime = timestamp;
    _nativeFrameCount++;
    _hasInjectedForCurrentNativeFrame = NO;
    if (layer && layer != _activeLayer) {
        _activeLayer = layer;
    }
    MetalFGWarper *currentWarper = _warper;
    BOOL enabled = _isEnabled;
    os_unfair_lock_unlock(&_syncLock);
    
    if (enabled && currentWarper) {
        simd_float2 touchVel = [[MetalFGTouchTracker sharedTracker] normalizedVelocityForScreenSize:CGSizeMake(texture.width, texture.height)];
        [currentWarper captureBaseTexture:texture withTimestamp:timestamp touchVelocity:touchVel];
    }
}

- (void)notifyNativeFramePresented:(id<MTLTexture>)texture
                       atTimestamp:(CFTimeInterval)timestamp
                       orientation:(simd_quatf)orientation {
    [self notifyNativeFramePresented:texture layer:_activeLayer atTimestamp:timestamp];
}

#pragma mark - Thermal Guard

// Adaptive GPU governor (sync thread). When the SoC silently lowers GPU clocks, the game alone still
// fits its 16.7ms frame but game + full S_{N-0.5} warp does not, and everything falls behind together.
// Full -> Lite on the first pressured 250ms window; Lite -> Full only after a run of clean windows,
// with exponential backoff (3s .. 30s) if Full keeps overloading the GPU again soon after.
static const CFTimeInterval kMFGGuardWindow = 0.25;
static const double kMFGGuardMinHold = 3.0;
static const double kMFGGuardMaxHold = 30.0;

- (void)evaluateThermalGuardAt:(CFTimeInterval)now {
    if (now - _govLastEval < kMFGGuardWindow) return;
    BOOL firstWindow = (_govLastEval == 0);
    _govLastEval = now;
    if (_govHoldSec <= 0) _govHoldSec = kMFGGuardMinHold;
    
    os_unfair_lock_lock(&_syncLock);
    unsigned frames = _govFrames, hitches = _govHitches, catchUps = _govCatchUps;
    double waitMaxMs = _govWaitMaxMs;
    _govFrames = 0;
    _govHitches = 0;
    _govCatchUps = 0;
    _govWaitMaxMs = 0.0;
    BOOL enabled = _isEnabled;
    MetalFGWarper *warper = _warper;
    os_unfair_lock_unlock(&_syncLock);
    
    MetalFGGpuStats gpu = {};
    MetalFGConsumeGpuStats(&gpu, MetalFGGpuStatsConsumerGuard);
    if (firstWindow) return;
    
    if (!enabled || !_thermalGuard) {
        if (_govLite) {
            NSLog(@"[MetalFG][Guard] Lite -> Full (%@)", enabled ? @"guard off" : @"FG off");
        }
        _govLite = NO;
        _govCleanSince = 0;
        _govHoldSec = kMFGGuardMinHold;
        _govWeakStreak = 0;
        warper.liteMode = NO;
        return;
    }
    // Menus / loading / paused game: too few frames to judge (a 30fps game still gives ~7), keep the current mode
    if (frames < 4) {
        _govCleanSince = 0;
        _govWeakStreak = 0;
        warper.liteMode = _govLite;
        return;
    }
    
    // The Ground Truth N blit costs the same for any content; when it inflates, the GPU is contended.
    // Strong evidence switches at once; weak evidence (one catch-up, a few hitches, a long wait — often
    // just game-side asset streaming on a cool phone) must repeat in 2 consecutive windows.
    BOOL nInflated = gpu.nativeCount >= 3 && gpu.nativeAvgMs > 1.5;
    BOOL strong = nInflated || catchUps >= 2;
    BOOL weak = catchUps >= 1 || hitches >= 2 || waitMaxMs > 20.0;
    _govWeakStreak = weak ? _govWeakStreak + 1 : 0;
    BOOL pressured = strong || _govWeakStreak >= 2;
    BOOL clean = !strong && !weak && gpu.nativeAvgMs < 1.0;
    
    if (!_govLite) {
        if (now - _govLastFullEnter > kMFGGuardMaxHold) _govHoldSec = kMFGGuardMinHold;
        if (pressured) {
            if (_govLastFullEnter > 0 && now - _govLastFullEnter < 10.0) {
                _govHoldSec = MIN(_govHoldSec * 2.0, kMFGGuardMaxHold);
            }
            _govLite = YES;
            _govCleanSince = 0;
            NSLog(@"[MetalFG][Guard] Full -> Lite (%@ catchUp=%u hitches=%u waitMax=%.1fms gpuN=%.2fms gpuS=%.2fms) hold=%.0fs",
                  strong ? @"strong" : @"sustained", catchUps, hitches, waitMaxMs, gpu.nativeAvgMs, gpu.synthAvgMs, _govHoldSec);
        }
    } else {
        if (!clean) {
            _govCleanSince = 0;
        } else if (_govCleanSince == 0) {
            _govCleanSince = now;
        } else if (now - _govCleanSince >= _govHoldSec) {
            _govLite = NO;
            _govCleanSince = 0;
            _govLastFullEnter = now;
            NSLog(@"[MetalFG][Guard] Lite -> Full (clean for %.0fs, gpuN=%.2fms gpuS=%.2fms)",
                  _govHoldSec, gpu.nativeAvgMs, gpu.synthAvgMs);
        }
    }
    warper.liteMode = _govLite;
}

- (void)onDisplayTick:(CADisplayLink *)link {
    @autoreleasepool {
        if (_isBackgrounded) return;
        
        [self evaluateThermalGuardAt:CACurrentMediaTime()];
        
        // Refresh period the system actually grants this display link (drops to ~16.7ms if capped at 60Hz)
        CFTimeInterval tickPeriod = link.targetTimestamp - link.timestamp;
        if (tickPeriod > 0.004 && tickPeriod < 0.050) {
            _diagTickPeriodSum += tickPeriod;
            _diagTickCount++;
        }
        
        // Periodic FPS logging & On-Screen Overlay update (every 1.0s, evaluated on display link tick)
        CFTimeInterval statsNow = CACurrentMediaTime();
        if (statsNow - _lastStatsLogTime >= 1.0) {
            double duration = statsNow - _lastStatsLogTime;
            
            os_unfair_lock_lock(&_syncLock);
            double nativeFps = (double)_nativeFrameCount / duration;
            double syntheticFps = (double)_syntheticFrameCount / duration;
            _nativeFrameCount = 0;
            _syntheticFrameCount = 0;
            _lastStatsLogTime = statsNow;
            double waitMaxMs = _diagWaitMaxMs;
            double lagMaxMs = _diagLagMaxMs;
            unsigned skippedN = _diagSkippedN;
            double gameGapMaxMs = _diagGameGapMaxMs;
            unsigned gameHitches = _diagGameHitches;
            _diagWaitMaxMs = 0.0;
            _diagLagMaxMs = 0.0;
            _diagSkippedN = 0;
            _diagGameGapMaxMs = 0.0;
            _diagGameHitches = 0;
            BOOL enabled = _isEnabled;
            os_unfair_lock_unlock(&_syncLock);
            
            double displayHz = _diagTickCount ? 1.0 / (_diagTickPeriodSum / _diagTickCount) : 0.0;
            _diagTickPeriodSum = 0.0;
            _diagTickCount = 0;
            
            MetalFGGpuStats gpu = {};
            MetalFGConsumeGpuStats(&gpu, MetalFGGpuStatsConsumerHUD);
            NSString *guardMode = !_thermalGuard ? @"off" : (_govLite ? @"Lite" : @"Full");
            
            NSProcessInfoThermalState thermal = [NSProcessInfo processInfo].thermalState;
            BOOL lowPower = [NSProcessInfo processInfo].isLowPowerModeEnabled;
            NSInteger systemMaxFps = MetalFGSystemMaxFPS;
            CFTimeInterval elapsed = statsNow - _sessionStartTime;
            
            // Update floating on-screen indicator
            [[MetalFGOverlay sharedOverlay] updateWithNativeFPS:nativeFps syntheticFPS:syntheticFps];
            
            NSString *maxText = systemMaxFps > 0 ? [NSString stringWithFormat:@"%ld", (long)systemMaxFps] : @"?";
            NSString *thermalLine = [NSString stringWithFormat:@"🌡 %@%@ %d:%02d │ %.0fHz max %@ │ gap %.0fms ×%u",
                                     MFGThermalStateName(thermal), lowPower ? @" LPM" : @"",
                                     (int)(elapsed / 60.0), (int)fmod(elapsed, 60.0),
                                     displayHz, maxText, gameGapMaxMs, gameHitches];
            NSString *pipelineLine = nil;
            BOOL pipelineHealthy = YES;
            if (enabled) {
                pipelineLine = [NSString stringWithFormat:@"GPU S %.1f/%.1f N %.1f │ wait %.0f │ lag %.0f │ skip %u │ %@",
                                gpu.synthAvgMs, gpu.synthMaxMs, gpu.nativeAvgMs, waitMaxMs, lagMaxMs, skippedN,
                                _thermalGuard ? guardMode : @"guard off"];
                // Our S+N work must leave the game room inside its 16.7ms frame; waits/lag > ~1 refresh = backpressure
                pipelineHealthy = (gpu.synthMaxMs + gpu.nativeMaxMs) < 8.0 && waitMaxMs < 9.0 && lagMaxMs < 9.0 && skippedN == 0;
            }
            [[MetalFGOverlay sharedOverlay] updateDiagnosticsWithThermalLine:thermalLine
                                                                thermalLevel:(NSInteger)thermal
                                                                pipelineLine:pipelineLine
                                                             pipelineHealthy:pipelineHealthy];
            
            // Read the real system cap on the main thread (UIKit); used by the next window
            dispatch_async(dispatch_get_main_queue(), ^{
                (void)[[UIScreen mainScreen] maximumFramesPerSecond];
            });
            
            NSLog(@"[MetalFG] Performance: Native: %.1f FPS | Synthetic: %.1f FPS | Total: %.1f FPS",
                  nativeFps, syntheticFps, nativeFps + syntheticFps);
            NSLog(@"[MetalFG][Thermal] t=%d:%02d state=%@ lpm=%d displayHz=%.1f sysMax=%ld | gameGapMax=%.1fms hitches=%u | FG=%d mode=%@ gpuS avg=%.2f max=%.2f (n=%u) [cache=%.2f me=%.2f warp=%.2f] gpuN avg=%.2f max=%.2f | waitMax=%.1fms lagMax=%.1fms skipN=%u",
                  (int)(elapsed / 60.0), (int)fmod(elapsed, 60.0), MFGThermalStateName(thermal), lowPower,
                  displayHz, (long)systemMaxFps, gameGapMaxMs, gameHitches, enabled, guardMode,
                  gpu.synthAvgMs, gpu.synthMaxMs, gpu.synthCount, gpu.cacheAvgMs, gpu.motionAvgMs, gpu.warpAvgMs,
                  gpu.nativeAvgMs, gpu.nativeMaxMs,
                  waitMaxMs, lagMaxMs, skippedN);
        }
        // Ground Truth Frame N is now presented from _presentQueue right after S_{N-0.5};
        // this tick only drives stats and keeps the 120Hz ProMotion range requested.
    }
}

@end
