#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <stdlib.h>

#import "../Headers/ShaderTypes.h"
#import "../Headers/TouchTracker.h"
#import "../Headers/MetalFGWarper.h"
#import "../Headers/MetalFGSynchronizer.h"
#import "../Headers/MetalFGOverlay.h"

// Minimum dimension threshold to filter out tiny HUDs/overlays (e.g. MetalHUD, CAPerfHud)
static const CGFloat kMinHUDDimension = 200.0;

// Global reference to the active game layer
static __weak CAMetalLayer *gActiveMetalLayer = nil;

// Helper: Determine if a layer is a candidate for the primary game rendering layer
static inline BOOL IsGameLayerCandidate(CAMetalLayer *layer) {
    if (!layer) return NO;
    
    // Ignore layers with names or classes indicating HUD/debug/metrics
    NSString *className = NSStringFromClass([layer class]);
    if ([className containsString:@"HUD"] ||
        [className containsString:@"Perf"] ||
        [className containsString:@"Debug"] ||
        [className containsString:@"Overlay"]) {
        return NO;
    }
    
    // If size is set, check that it's larger than tiny HUD overlays
    CGSize drawableSize = layer.drawableSize;
    if (drawableSize.width > 0 && drawableSize.height > 0) {
        if (drawableSize.width < 250.0 || drawableSize.height < 150.0) {
            return NO;
        }
    }
    
    return YES;
}

// ============================================================================
// Hook: Unlock 120Hz ProMotion on iOS 16 Devices
// ============================================================================
%hook UIScreen

- (NSInteger)maximumFramesPerSecond {
    // Remember the real system cap for the thermal diagnostics HUD, but keep unlocking 120Hz for the game
    MetalFGSystemMaxFPS = %orig;
    return 120;
}

%end

// ============================================================================
// Hook: NSBundle to enable ProMotion 120Hz for any game
// (Bypasses iOS 16 ProMotion 60Hz throttle on games lacking this plist key)
// ============================================================================
%hook NSBundle

- (id)objectForInfoDictionaryKey:(NSString *)key {
    if ([key isEqualToString:@"CADisableMinimumFrameDurationOnPhone"]) {
        return @YES;
    }
    return %orig;
}

- (NSDictionary *)infoDictionary {
    NSDictionary *orig = %orig;
    if (orig && !orig[@"CADisableMinimumFrameDurationOnPhone"]) {
        NSMutableDictionary *dict = [orig mutableCopy];
        dict[@"CADisableMinimumFrameDurationOnPhone"] = @YES;
        return dict;
    }
    return orig;
}

%end

// ============================================================================
// Hook: CAMetalLayer Lifecycle & Swapchain Headroom
// ============================================================================
%hook CAMetalLayer

- (void)setFramebufferOnly:(BOOL)framebufferOnly {
    if (IsGameLayerCandidate(self)) {
        %orig(NO);
    } else {
        %orig(framebufferOnly);
    }
}

- (void)setDevice:(id<MTLDevice>)device {
    %orig(device);
    
    if (IsGameLayerCandidate(self)) {
        self.maximumDrawableCount = 3;
        self.framebufferOnly = NO;
        if (@available(iOS 16.0, *)) {
            // Avoid driver deadlocks when GPU queue backpressure is high
            self.allowsNextDrawableTimeout = YES;
        }
        gActiveMetalLayer = self;
        [[MetalFGSynchronizer sharedSynchronizer] startSynchronizerWithLayer:self
                                                                    device:device
                                                               pixelFormat:self.pixelFormat];
    }
}

- (id<CAMetalDrawable>)nextDrawable {
    if (IsGameLayerCandidate(self)) {
        if (self.maximumDrawableCount < 3) {
            self.maximumDrawableCount = 3;
        }
        if (self.framebufferOnly) {
            self.framebufferOnly = NO;
        }
        if (@available(iOS 16.0, *)) {
            self.allowsNextDrawableTimeout = YES;
        }
        
        gActiveMetalLayer = self;
        
        if ([MetalFGSynchronizer sharedSynchronizer].activeLayer != self) {
            [[MetalFGSynchronizer sharedSynchronizer] startSynchronizerWithLayer:self
                                                                        device:self.device
                                                                   pixelFormat:self.pixelFormat];
        }
    }
    return %orig;
}

%end

// ============================================================================
// Helper: Process Native Frame Presentation
// ============================================================================
static inline void ProcessNativePresentation(id<CAMetalDrawable> drawable) {
    if (!drawable) return;
    
    // 1. Recursion guard: ignore our own synthetic warp frames
    NSNumber *isSynthetic = objc_getAssociatedObject(drawable, &kMetalFGIsSyntheticKey);
    if (isSynthetic && [isSynthetic boolValue]) {
        return;
    }
    
    id<MTLTexture> texture = drawable.texture;
    if (!texture) return;
    
    // 3. HUD / Overlay guard: ignore small textures (e.g. CAPerfHud / MetalHUD)
    if (texture.width < 250 || texture.height < 150) {
        return;
    }
    
    // 4. Bind active layer if not already bound
    CAMetalLayer *activeLayer = [MetalFGSynchronizer sharedSynchronizer].activeLayer;
    if (!activeLayer && drawable.layer) {
        activeLayer = drawable.layer;
        activeLayer.framebufferOnly = NO;
        [[MetalFGSynchronizer sharedSynchronizer] startSynchronizerWithLayer:activeLayer
                                                                    device:activeLayer.device
                                                               pixelFormat:activeLayer.pixelFormat];
    }
    
    // 5. If layer is set, ensure this drawable belongs to the game layer
    if (activeLayer && drawable.layer && drawable.layer != activeLayer) {
        return;
    }
    
    [[MetalFGSynchronizer sharedSynchronizer] notifyNativeFrameRendered:drawable];
}

// ============================================================================
// Hook: CAMetalDrawable Direct Presentations
// ============================================================================
%hook CAMetalDrawable

- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {
    NSNumber *isSynthetic = objc_getAssociatedObject(self, &kMetalFGIsSyntheticKey);
    if ((!isSynthetic || ![isSynthetic boolValue]) && [MetalFGSynchronizer sharedSynchronizer].isEnabled) {
        CFTimeInterval durationCap = duration / 2.0;
        %orig(durationCap);
        return;
    }
    %orig(duration);
}

%end

// ============================================================================
// Hook: MTLCommandBuffer Presentations
// ============================================================================
@interface _MTLCommandBuffer : NSObject <MTLCommandBuffer>
@end

%hook _MTLCommandBuffer

- (void)presentDrawable:(id<MTLDrawable>)drawable {
    if ([drawable conformsToProtocol:@protocol(CAMetalDrawable)]) {
        id<CAMetalDrawable> metalDrawable = (id<CAMetalDrawable>)drawable;
        NSNumber *isSynthetic = objc_getAssociatedObject(metalDrawable, &kMetalFGIsSyntheticKey);
        if (!isSynthetic || ![isSynthetic boolValue]) {
            id<MTLTexture> tex = metalDrawable.texture;
            BOOL isGameDrawable = (tex && tex.width >= 250 && tex.height >= 150 && IsGameLayerCandidate(metalDrawable.layer));
            if (isGameDrawable && [MetalFGSynchronizer sharedSynchronizer].isEnabled) {
                [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                    ProcessNativePresentation(metalDrawable);
                }];
                return; // Suppress direct presentation: Option 3 presents S_{N-0.5} upon completion!
            }
            [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                ProcessNativePresentation(metalDrawable);
            }];
        }
    }
    %orig(drawable);
}

- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)presentationTime {
    if ([drawable conformsToProtocol:@protocol(CAMetalDrawable)]) {
        id<CAMetalDrawable> metalDrawable = (id<CAMetalDrawable>)drawable;
        NSNumber *isSynthetic = objc_getAssociatedObject(metalDrawable, &kMetalFGIsSyntheticKey);
        if (!isSynthetic || ![isSynthetic boolValue]) {
            id<MTLTexture> tex = metalDrawable.texture;
            BOOL isGameDrawable = (tex && tex.width >= 250 && tex.height >= 150 && IsGameLayerCandidate(metalDrawable.layer));
            if (isGameDrawable && [MetalFGSynchronizer sharedSynchronizer].isEnabled) {
                [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                    ProcessNativePresentation(metalDrawable);
                }];
                return; // Suppress direct presentation: Option 3 presents S_{N-0.5} upon completion!
            }
            [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                ProcessNativePresentation(metalDrawable);
            }];
        }
    }
    %orig(drawable, presentationTime);
}

- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration {
    if ([drawable conformsToProtocol:@protocol(CAMetalDrawable)]) {
        id<CAMetalDrawable> metalDrawable = (id<CAMetalDrawable>)drawable;
        NSNumber *isSynthetic = objc_getAssociatedObject(metalDrawable, &kMetalFGIsSyntheticKey);
        if (!isSynthetic || ![isSynthetic boolValue]) {
            id<MTLTexture> tex = metalDrawable.texture;
            BOOL isGameDrawable = (tex && tex.width >= 250 && tex.height >= 150 && IsGameLayerCandidate(metalDrawable.layer));
            if (isGameDrawable && [MetalFGSynchronizer sharedSynchronizer].isEnabled) {
                [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                    ProcessNativePresentation(metalDrawable);
                }];
                return; // Suppress direct presentation: Option 3 presents S_{N-0.5} upon completion!
            }
            [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                ProcessNativePresentation(metalDrawable);
            }];
        }
    }
    %orig(drawable, duration);
}

%end

// ============================================================================
// Hook: UIWindow makeKeyAndVisible & touch event dispatching
// ============================================================================
%hook UIWindow

- (void)sendEvent:(UIEvent *)event {
    %orig(event);
    if (event.type == UIEventTypeTouches) {
        [[MetalFGTouchTracker sharedTracker] processTouchEvent:event];
    }
}

- (void)makeKeyAndVisible {
    %orig;
    NSString *className = NSStringFromClass([self class]);
    if (![className containsString:@"MetalFGOverlay"] && gActiveMetalLayer != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[MetalFGOverlay sharedOverlay] show];
        });
    }
}

%end

// ============================================================================
// Constructor & Safe Process Filtering (Dopamine Userspace Reboot Safe)
// ============================================================================
%ctor {
    @autoreleasepool {
        const char *progname = getprogname();
        if (!progname) return;
        
        // Verify executable path via dyld first
        char execPath[1024];
        uint32_t size = sizeof(execPath);
        if (_NSGetExecutablePath(execPath, &size) != 0) {
            return;
        }
        
        // POSITIVE WHITELIST: Strictly require user/AppStore/TrollStore app bundle path!
        // On iOS 15/16, all third-party games reside in /var/containers/Bundle/Application/<UUID>/<App>.app/
        // System daemons (backboardd, SpringBoard, PreBoard, launchd, CARenderServer) and jailbreak utilities
        // NEVER reside in /var/containers/Bundle/Application/, preventing any userspace reboot freeze.
        if (strstr(execPath, "/var/containers/Bundle/Application/") == NULL) {
            return;
        }
        
        // Strictly ensure this binary is inside a main .app bundle and NOT an app extension (.appex) or XPC service
        if (strstr(execPath, ".app/") == NULL ||
            strstr(execPath, ".appex/") != NULL ||
            strstr(execPath, ".xpc/") != NULL) {
            return;
        }
        
        // Reject known non-game utilities & package managers even if installed in user containers
        if (strcmp(progname, "Sileo") == 0 ||
            strcmp(progname, "Zebra") == 0 ||
            strcmp(progname, "Dopamine") == 0 ||
            strcmp(progname, "TrollStore") == 0 ||
            strcmp(progname, "Filza") == 0) {
            return;
        }
        
        // Check CFBundleIdentifier if available at constructor time
        CFBundleRef mainBundle = CFBundleGetMainBundle();
        if (mainBundle) {
            CFStringRef cfBundleId = CFBundleGetIdentifier(mainBundle);
            if (cfBundleId) {
                if (CFStringHasPrefix(cfBundleId, CFSTR("com.apple.")) ||
                    CFStringHasPrefix(cfBundleId, CFSTR("com.opa334.")) ||
                    CFStringHasPrefix(cfBundleId, CFSTR("org.coolstar."))) {
                    return;
                }
            }
        }
        
        NSLog(@"==================================================");
        NSLog(@"[MetalFG] Initializing MetalFG v3.0.0 (SMFG 1.3 True-Midpoint Engine) for target: %s (%s)", progname, execPath);
        NSLog(@"==================================================");
        
        // Initialize Logos hooks strictly for this app process
        %init;
        
        // Ensure overlay is shown when application becomes active or scene activates (only if a game Metal layer is active)
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            if (gActiveMetalLayer != nil) {
                [[MetalFGOverlay sharedOverlay] show];
            }
        }];
        
        [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            if (gActiveMetalLayer != nil) {
                [[MetalFGOverlay sharedOverlay] show];
            }
        }];
    }
}
