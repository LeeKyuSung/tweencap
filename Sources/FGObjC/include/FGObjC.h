#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>

NS_ASSUME_NONNULL_BEGIN

/// Calls VTFrameProcessor's processWithCommandBuffer:parameters:.
/// If an Objective-C exception is thrown inside, returns "name: reason" instead of crashing the app
/// (nil when there was no exception). Swift cannot catch Objective-C exceptions, so they are caught here.
/// Observed exception: -[__NSArrayM insertObject:atIndex:] with nil, after the process ran out of Mach ports.
FOUNDATION_EXPORT NSString *_Nullable FGProcessWithCommandBuffer(VTFrameProcessor *processor,
                                                                  id<MTLCommandBuffer> commandBuffer,
                                                                  id<VTFrameProcessorParameters> parameters);

/// Calls processWithParameters:frameOutputHandler: (the same call behind Swift's process(parameters:) stream).
/// The Metal variant (processWithCommandBuffer) leaks one Mach port per call (seen on macOS 27.2.1), and after about
/// 65,000 calls the process runs out of ports and dies with an exception. This variant does not leak and is as fast.
/// Calls `done` exactly once, when all output frames are delivered (isFinal) or on error. If an Objective-C exception
/// is thrown while calling, returns "name: reason" (nil when there was no exception).
FOUNDATION_EXPORT NSString *_Nullable FGProcessWithParameters(VTFrameProcessor *processor,
                                                               id<VTFrameProcessorParameters> parameters,
                                                               void (^done)(NSError *_Nullable error));

NS_ASSUME_NONNULL_END
