#import "FGObjC.h"

NSString *FGProcessWithCommandBuffer(VTFrameProcessor *processor, id<MTLCommandBuffer> commandBuffer,
                                     id<VTFrameProcessorParameters> parameters) {
    @try {
        [processor processWithCommandBuffer:commandBuffer parameters:parameters];
        return nil;
    } @catch (NSException *e) {
        return [NSString stringWithFormat:@"%@: %@", e.name, e.reason ?: @""];
    }
}

NSString *FGProcessWithParameters(VTFrameProcessor *processor, id<VTFrameProcessorParameters> parameters,
                                  void (^done)(NSError *_Nullable error)) {
    // Call `done` only once, even if both an error and the final frame arrive, or a callback arrives after an exception
    __block BOOL finished = NO;
    NSLock *lock = [NSLock new];
    BOOL (^claim)(void) = ^BOOL {
        [lock lock];
        BOOL first = !finished;
        finished = YES;
        [lock unlock];
        return first;
    };
    @try {
        [processor processWithParameters:parameters
                      frameOutputHandler:^(id<VTFrameProcessorParameters> p, CMTime pts, BOOL isFinal, NSError *error) {
            if ((error != nil || isFinal) && claim()) done(error);
        }];
        return nil;
    } @catch (NSException *e) {
        claim();
        return [NSString stringWithFormat:@"%@: %@", e.name, e.reason ?: @""];
    }
}
