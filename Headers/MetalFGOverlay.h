#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface MetalFGOverlay : UIView

+ (instancetype)sharedOverlay;

// Display the floating badge on the active game window
- (void)show;

// Update real-time measured framerate stats
- (void)updateWithNativeFPS:(double)nativeFps
               syntheticFPS:(double)syntheticFps;

// Update per-second display pacing stats (on-screen holds of ~8.3ms vs any other duration)
- (void)updatePacingWithSyntheticOnTime:(unsigned)sOnTime
                          syntheticLate:(unsigned)sLate
                           nativeOnTime:(unsigned)nOnTime
                             nativeLate:(unsigned)nLate
                                dropped:(unsigned)dropped
                            orderBreaks:(unsigned)orderBreaks;

// Thermal research lines: device thermal state / display refresh / game cadence, and MetalFG's own
// GPU cost + pipeline backpressure (pipelineLine is nil while FG is off). thermalLevel = NSProcessInfoThermalState.
- (void)updateDiagnosticsWithThermalLine:(NSString *)thermalLine
                            thermalLevel:(NSInteger)thermalLevel
                            pipelineLine:(nullable NSString *)pipelineLine
                         pipelineHealthy:(BOOL)pipelineHealthy;

// Open/close the live tuning panel
- (void)toggleTuningPanel;

@end

NS_ASSUME_NONNULL_END

