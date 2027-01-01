#import <Foundation/Foundation.h>
#import "lyrelight_ffi.h"

NS_ASSUME_NONNULL_BEGIN

/// Core Audio process tap + private aggregate. Implemented in Objective-C so
/// Swift 6 SendNonSendable does not crash on the throwing tap setup path.
@interface ProcessTapSession : NSObject

- (instancetype)initWithRing:(LyrelightPcmRing *)ring NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, copy, nullable) void (^onPermissionAllowed)(void);
@property (nonatomic, copy, nullable) void (^onTapFailed)(OSStatus status);
@property (nonatomic, copy, nullable) void (^onSampleRateChanged)(double sampleRate);

- (BOOL)startAndReturnError:(NSError *_Nullable *_Nullable)error;
- (void)stop;
@property (nonatomic, readonly, getter=isRunning) BOOL running;

@end

NS_ASSUME_NONNULL_END
