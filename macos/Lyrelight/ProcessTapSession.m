#import "ProcessTapSession.h"

#import "GlowTapIOProc.h"

#import <AppKit/AppKit.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#import <unistd.h>

static NSString *const kLyrelightTapErrorDomain = @"app.lyrelight.tap";

static AudioObjectID LyrelightDefaultOutputDevice(void) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    OSStatus status = AudioObjectGetPropertyData(
        kAudioObjectSystemObject, &addr, 0, NULL, &size, &device);
    return status == noErr ? device : kAudioObjectUnknown;
}

static NSString *_Nullable LyrelightStringProperty(AudioObjectID device, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress addr = {
        selector,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    OSStatus status = AudioObjectGetPropertyData(device, &addr, 0, NULL, &size, &value);
    if (status != noErr || value == NULL) {
        return nil;
    }
    return CFBridgingRelease(value);
}

static BOOL LyrelightGetUInt32(
    AudioObjectID device,
    AudioObjectPropertySelector selector,
    AudioObjectPropertyScope scope,
    UInt32 *outValue
) {
    AudioObjectPropertyAddress addr = {selector, scope, kAudioObjectPropertyElementMain};
    UInt32 value = 0;
    UInt32 size = sizeof(value);
    OSStatus status = AudioObjectGetPropertyData(device, &addr, 0, NULL, &size, &value);
    if (status != noErr) {
        return NO;
    }
    *outValue = value;
    return YES;
}

static AudioObjectID LyrelightTranslateUID(NSString *uid) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef cfUID = (__bridge CFStringRef)uid;
    AudioObjectID outDev = kAudioObjectUnknown;
    UInt32 outSize = sizeof(outDev);
    OSStatus status = AudioObjectGetPropertyData(
        kAudioObjectSystemObject,
        &addr,
        sizeof(cfUID),
        &cfUID,
        &outSize,
        &outDev);
    return status == noErr ? outDev : kAudioObjectUnknown;
}

static AudioObjectID LyrelightProcessObject(pid_t pid) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyTranslatePIDToProcessObject,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectID outObj = kAudioObjectUnknown;
    UInt32 outSize = sizeof(outObj);
    OSStatus status = AudioObjectGetPropertyData(
        kAudioObjectSystemObject, &addr, sizeof(pid), &pid, &outSize, &outObj);
    if (status != noErr) {
        return kAudioObjectUnknown;
    }
    return outObj;
}

static UInt32 LyrelightBufferCount(AudioObjectID device, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        scope,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &addr, 0, NULL, &size) != noErr || size == 0) {
        return 0;
    }
    AudioBufferList *list = (AudioBufferList *)malloc(size);
    if (!list) {
        return 0;
    }
    UInt32 count = 0;
    if (AudioObjectGetPropertyData(device, &addr, 0, NULL, &size, list) == noErr) {
        count = list->mNumberBuffers;
    }
    free(list);
    return count;
}

static Float64 LyrelightNominalSampleRate(AudioObjectID device) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    Float64 rate = 48000;
    UInt32 size = sizeof(rate);
    OSStatus status = AudioObjectGetPropertyData(device, &addr, 0, NULL, &size, &rate);
    return (status == noErr && rate > 0) ? rate : 48000;
}

static void LyrelightSetBufferFrameSize(AudioObjectID device, UInt32 desired) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyBufferFrameSize,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 frames = desired;
    AudioObjectSetPropertyData(device, &addr, 0, NULL, sizeof(frames), &frames);
}

static BOOL LyrelightStreamFormat(
    AudioObjectID device,
    AudioObjectPropertyScope scope,
    AudioStreamBasicDescription *outFormat
) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamFormat,
        scope,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = sizeof(*outFormat);
    return AudioObjectGetPropertyData(device, &addr, 0, NULL, &size, outFormat) == noErr;
}

@interface ProcessTapSession ()
@property (nonatomic, assign) LyrelightPcmRing *ring;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) AudioObjectID tapID;
@property (nonatomic, assign) AudioObjectID aggregateID;
@property (nonatomic, assign) AudioObjectID watchedOutputID;
@property (nonatomic, assign) AudioDeviceIOProcID ioProcID;
@property (nonatomic, assign) LyrelightTapContext *tapContext;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL sleeping;
@property (nonatomic, assign) BOOL recovering;
@property (nonatomic, copy, nullable) AudioObjectPropertyListenerBlock defaultOutputListener;
@property (nonatomic, copy, nullable) AudioObjectPropertyListenerBlock deviceAliveListener;
@property (nonatomic, strong, nullable) id sleepObserver;
@property (nonatomic, strong, nullable) id wakeObserver;
@property (nonatomic, strong, nullable) dispatch_source_t watchdog;
@property (nonatomic, assign) uint64_t lastCallbacks;
@property (nonatomic, assign) int staleTicks;
@end

@implementation ProcessTapSession

- (instancetype)initWithRing:(LyrelightPcmRing *)ring {
    self = [super init];
    if (self) {
        _ring = ring;
        _queue = dispatch_queue_create("app.lyrelight.process-tap", DISPATCH_QUEUE_SERIAL);
        _tapID = kAudioObjectUnknown;
        _aggregateID = kAudioObjectUnknown;
        _watchedOutputID = kAudioObjectUnknown;
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (BOOL)isRunning {
    __block BOOL running = NO;
    dispatch_sync(self.queue, ^{
        running = self.started && self.tapID != kAudioObjectUnknown;
    });
    return running;
}

- (BOOL)startAndReturnError:(NSError **)error {
    __block BOOL ok = NO;
    __block NSError *localError = nil;
    dispatch_sync(self.queue, ^{
        ok = [self createAndStartLocked:&localError];
        if (ok) {
            self.started = YES;
            [self installListenersLocked];
            [self startWatchdogLocked];
        }
    });
    if (!ok && error) {
        *error = localError;
    }
    return ok;
}

- (void)stop {
    dispatch_sync(self.queue, ^{
        self.started = NO;
        [self stopWatchdogLocked];
        [self removeListenersLocked];
        [self teardownLocked];
    });
}

- (BOOL)createAndStartLocked:(NSError **)error {
    NSMutableArray<NSNumber *> *excluded = [NSMutableArray array];
    AudioObjectID selfObj = LyrelightProcessObject(NSProcessInfo.processInfo.processIdentifier);
    if (selfObj != kAudioObjectUnknown) {
        [excluded addObject:@(selfObj)];
    }

    CATapDescription *tapDesc =
        [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:excluded];
    tapDesc.name = @"LyrelightProcessTap";
    [tapDesc setPrivate:YES];
    tapDesc.muteBehavior = CATapUnmuted;
    NSString *tapUID = tapDesc.UUID.UUIDString;

    AudioObjectID newTap = kAudioObjectUnknown;
    OSStatus tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTap);
    if (tapStatus != noErr || newTap == kAudioObjectUnknown) {
        if (self.onTapFailed) {
            self.onTapFailed(tapStatus);
        }
        if (error) {
            *error = [NSError errorWithDomain:kLyrelightTapErrorDomain
                                         code:tapStatus
                                     userInfo:@{
                                         NSLocalizedDescriptionKey:
                                             [NSString stringWithFormat:
                                                 @"AudioHardwareCreateProcessTap failed (%d)",
                                                 (int)tapStatus]
                                     }];
        }
        return NO;
    }
    if (self.onPermissionAllowed) {
        self.onPermissionAllowed();
    }

    AudioObjectID outDev = LyrelightDefaultOutputDevice();
    AudioObjectID clockID = outDev;
    NSString *clockUID = nil;
    UInt32 transport = 0;
    if (outDev != kAudioObjectUnknown &&
        LyrelightGetUInt32(outDev, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, &transport) &&
        transport == kAudioDeviceTransportTypeAggregate) {
        NSString *mainUID = LyrelightStringProperty(outDev, kAudioAggregateDevicePropertyMainSubDevice);
        if (mainUID.length > 0) {
            AudioObjectID sub = LyrelightTranslateUID(mainUID);
            if (sub != kAudioObjectUnknown) {
                clockID = sub;
                clockUID = mainUID;
            }
        }
    }
    if (!clockUID && outDev != kAudioObjectUnknown) {
        clockUID = LyrelightStringProperty(outDev, kAudioDevicePropertyDeviceUID);
        clockID = outDev;
    }

    NSMutableDictionary *agg = [@{
        @(kAudioAggregateDeviceNameKey): @"LyrelightTapAggregate",
        @(kAudioAggregateDeviceUIDKey): [NSString stringWithFormat:@"app.lyrelight.tap.%@", NSUUID.UUID.UUIDString],
        @(kAudioAggregateDeviceIsPrivateKey): @YES,
        @(kAudioAggregateDeviceIsStackedKey): @NO,
        @(kAudioAggregateDeviceTapAutoStartKey): @YES,
        @(kAudioAggregateDeviceTapListKey): @[
            @{
                @(kAudioSubTapUIDKey): tapUID,
                @(kAudioSubTapDriftCompensationKey): @YES,
            }
        ],
    } mutableCopy];

    BOOL tapOnly = YES;
    if (clockUID.length > 0) {
        agg[@(kAudioAggregateDeviceMainSubDeviceKey)] = clockUID;
        agg[@(kAudioAggregateDeviceSubDeviceListKey)] = @[ @{ @(kAudioSubDeviceUIDKey): clockUID } ];
        tapOnly = NO;
    }

    AudioObjectID newAgg = kAudioObjectUnknown;
    OSStatus aggStatus = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg, &newAgg);
    if (aggStatus != noErr && !tapOnly) {
        [agg removeObjectForKey:@(kAudioAggregateDeviceMainSubDeviceKey)];
        [agg removeObjectForKey:@(kAudioAggregateDeviceSubDeviceListKey)];
        tapOnly = YES;
        aggStatus = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg, &newAgg);
    }
    if (aggStatus != noErr || newAgg == kAudioObjectUnknown) {
        AudioHardwareDestroyProcessTap(newTap);
        if (error) {
            *error = [NSError errorWithDomain:kLyrelightTapErrorDomain
                                         code:aggStatus
                                     userInfo:@{
                                         NSLocalizedDescriptionKey:
                                             [NSString stringWithFormat:
                                                 @"AudioHardwareCreateAggregateDevice failed (%d)",
                                                 (int)aggStatus]
                                     }];
        }
        return NO;
    }

    LyrelightSetBufferFrameSize(newAgg, 256);
    Float64 sampleRate = LyrelightNominalSampleRate(newAgg);
    AudioStreamBasicDescription format = {0};
    BOOL haveFormat = LyrelightStreamFormat(newAgg, kAudioDevicePropertyScopeInput, &format);
    UInt32 channels = haveFormat && format.mChannelsPerFrame > 0 ? format.mChannelsPerFrame : 2;
    BOOL nonInterleaved = haveFormat && ((format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0);
    UInt32 aggIn = LyrelightBufferCount(newAgg, kAudioDevicePropertyScopeInput);
    UInt32 subIn = 0;
    if (!tapOnly && clockID != kAudioObjectUnknown) {
        subIn = LyrelightBufferCount(clockID, kAudioDevicePropertyScopeInput);
    }
    UInt32 tapOffset = (subIn < aggIn) ? subIn : 0;

    LyrelightTapContext *ctx =
        lyrelight_tap_ctx_new(self.ring, channels, nonInterleaved ? 1 : 0, tapOffset);
    if (!ctx) {
        AudioHardwareDestroyAggregateDevice(newAgg);
        AudioHardwareDestroyProcessTap(newTap);
        if (error) {
            *error = [NSError errorWithDomain:kLyrelightTapErrorDomain
                                         code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: @"Failed to allocate tap context"}];
        }
        return NO;
    }

    AudioDeviceIOProcID procID = NULL;
    OSStatus procStatus = AudioDeviceCreateIOProcID(newAgg, lyrelight_tap_ioproc, ctx, &procID);
    if (procStatus != noErr || procID == NULL) {
        lyrelight_tap_ctx_free(ctx);
        AudioHardwareDestroyAggregateDevice(newAgg);
        AudioHardwareDestroyProcessTap(newTap);
        if (error) {
            *error = [NSError errorWithDomain:kLyrelightTapErrorDomain
                                         code:procStatus
                                     userInfo:@{
                                         NSLocalizedDescriptionKey:
                                             [NSString stringWithFormat:
                                                 @"AudioDeviceCreateIOProcID failed (%d)",
                                                 (int)procStatus]
                                     }];
        }
        return NO;
    }

    OSStatus startStatus = AudioDeviceStart(newAgg, procID);
    if (startStatus != noErr) {
        AudioDeviceDestroyIOProcID(newAgg, procID);
        lyrelight_tap_ctx_free(ctx);
        AudioHardwareDestroyAggregateDevice(newAgg);
        AudioHardwareDestroyProcessTap(newTap);
        if (error) {
            *error = [NSError errorWithDomain:kLyrelightTapErrorDomain
                                         code:startStatus
                                     userInfo:@{
                                         NSLocalizedDescriptionKey:
                                             [NSString stringWithFormat:
                                                 @"AudioDeviceStart failed (%d)",
                                                 (int)startStatus]
                                     }];
        }
        return NO;
    }

    self.tapID = newTap;
    self.aggregateID = newAgg;
    self.watchedOutputID = outDev;
    self.ioProcID = procID;
    self.tapContext = ctx;
    self.lastCallbacks = 0;
    self.staleTicks = 0;
    if (self.onSampleRateChanged) {
        self.onSampleRateChanged(sampleRate);
    }
    [self installDeviceAliveListenerLocked];
    return YES;
}

- (void)teardownLocked {
    [self removeDeviceAliveListenerLocked];
    if (self.tapContext) {
        lyrelight_tap_ctx_set_active(self.tapContext, 0);
    }
    if (self.aggregateID != kAudioObjectUnknown && self.ioProcID) {
        AudioDeviceStop(self.aggregateID, self.ioProcID);
        AudioDeviceDestroyIOProcID(self.aggregateID, self.ioProcID);
    }
    self.ioProcID = NULL;
    if (self.tapContext) {
        lyrelight_tap_ctx_free(self.tapContext);
        self.tapContext = NULL;
    }
    if (self.aggregateID != kAudioObjectUnknown) {
        AudioHardwareDestroyAggregateDevice(self.aggregateID);
        self.aggregateID = kAudioObjectUnknown;
    }
    if (self.tapID != kAudioObjectUnknown) {
        AudioHardwareDestroyProcessTap(self.tapID);
        self.tapID = kAudioObjectUnknown;
    }
    self.watchedOutputID = kAudioObjectUnknown;
}

- (void)installListenersLocked {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    __weak ProcessTapSession *weakSelf = self;
    self.defaultOutputListener = ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
        (void)inNumberAddresses;
        (void)inAddresses;
        [weakSelf scheduleRecovery];
    };
    AudioObjectAddPropertyListenerBlock(
        kAudioObjectSystemObject, &addr, self.queue, self.defaultOutputListener);

    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    self.sleepObserver = [nc addObserverForName:NSWorkspaceWillSleepNotification
                                         object:nil
                                          queue:nil
                                     usingBlock:^(NSNotification *note) {
                                         (void)note;
                                         ProcessTapSession *strongSelf = weakSelf;
                                         if (!strongSelf) {
                                             return;
                                         }
                                         dispatch_async(strongSelf.queue, ^{
                                             if (!strongSelf.started) {
                                                 return;
                                             }
                                             strongSelf.sleeping = YES;
                                             [strongSelf teardownLocked];
                                         });
                                     }];
    self.wakeObserver = [nc addObserverForName:NSWorkspaceDidWakeNotification
                                        object:nil
                                         queue:nil
                                    usingBlock:^(NSNotification *note) {
                                        (void)note;
                                        ProcessTapSession *strongSelf = weakSelf;
                                        if (!strongSelf) {
                                            return;
                                        }
                                        dispatch_async(strongSelf.queue, ^{
                                            if (!strongSelf.started) {
                                                return;
                                            }
                                            strongSelf.sleeping = NO;
                                            [strongSelf recoverLocked];
                                        });
                                    }];
}

- (void)installDeviceAliveListenerLocked {
    if (self.watchedOutputID == kAudioObjectUnknown) {
        return;
    }
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsAlive,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    __weak ProcessTapSession *weakSelf = self;
    self.deviceAliveListener = ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
        (void)inNumberAddresses;
        (void)inAddresses;
        [weakSelf scheduleRecovery];
    };
    AudioObjectAddPropertyListenerBlock(
        self.watchedOutputID, &addr, self.queue, self.deviceAliveListener);
}

- (void)removeDeviceAliveListenerLocked {
    if (self.watchedOutputID != kAudioObjectUnknown && self.deviceAliveListener) {
        AudioObjectPropertyAddress addr = {
            kAudioDevicePropertyDeviceIsAlive,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectRemovePropertyListenerBlock(
            self.watchedOutputID, &addr, self.queue, self.deviceAliveListener);
    }
    self.deviceAliveListener = nil;
}

- (void)removeListenersLocked {
    [self removeDeviceAliveListenerLocked];
    if (self.defaultOutputListener) {
        AudioObjectPropertyAddress addr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectRemovePropertyListenerBlock(
            kAudioObjectSystemObject, &addr, self.queue, self.defaultOutputListener);
        self.defaultOutputListener = nil;
    }
    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    if (self.sleepObserver) {
        [nc removeObserver:self.sleepObserver];
        self.sleepObserver = nil;
    }
    if (self.wakeObserver) {
        [nc removeObserver:self.wakeObserver];
        self.wakeObserver = nil;
    }
}

- (void)startWatchdogLocked {
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(
        timer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
        (uint64_t)(1.0 * NSEC_PER_SEC),
        (uint64_t)(0.1 * NSEC_PER_SEC));
    __weak ProcessTapSession *weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        ProcessTapSession *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.started || strongSelf.sleeping || strongSelf.recovering) {
            return;
        }
        LyrelightTapSnapshot snap = {0};
        if (strongSelf.tapContext) {
            lyrelight_tap_ctx_snapshot(strongSelf.tapContext, &snap);
        }
        UInt32 runningSomewhere = 0;
        BOOL running = strongSelf.watchedOutputID != kAudioObjectUnknown &&
            LyrelightGetUInt32(
                strongSelf.watchedOutputID,
                kAudioDevicePropertyDeviceIsRunningSomewhere,
                kAudioObjectPropertyScopeGlobal,
                &runningSomewhere) &&
            runningSomewhere != 0;
        if (snap.callback_count == strongSelf.lastCallbacks) {
            if (running) {
                strongSelf.staleTicks += 1;
                if (strongSelf.staleTicks >= 3) {
                    strongSelf.staleTicks = 0;
                    [strongSelf recoverLocked];
                }
            } else {
                strongSelf.staleTicks = 0;
            }
        } else {
            strongSelf.lastCallbacks = snap.callback_count;
            strongSelf.staleTicks = 0;
        }
    });
    self.watchdog = timer;
    dispatch_resume(timer);
}

- (void)stopWatchdogLocked {
    if (self.watchdog) {
        dispatch_source_cancel(self.watchdog);
        self.watchdog = nil;
    }
}

- (void)scheduleRecovery {
    __weak ProcessTapSession *weakSelf = self;
    dispatch_async(self.queue, ^{
        ProcessTapSession *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.started || strongSelf.sleeping) {
            return;
        }
        [strongSelf recoverLocked];
    });
}

- (void)recoverLocked {
    if (self.recovering) {
        return;
    }
    self.recovering = YES;
    [self teardownLocked];
    usleep(120000);
    for (int attempt = 1; attempt <= 5; attempt++) {
        NSError *error = nil;
        if ([self createAndStartLocked:&error]) {
            self.recovering = NO;
            return;
        }
        usleep((useconds_t)attempt * 150000);
    }
    self.recovering = NO;
}

@end
