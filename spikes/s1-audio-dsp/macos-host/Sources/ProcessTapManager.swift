import AppKit
import CoreAudio
import Foundation

struct AudioDeviceInfo {
    let id: AudioObjectID
    let uid: String
    let name: String
    let sampleRate: Double
    let outputChannels: UInt32
}

struct TapSessionInfo {
    let tapID: AudioObjectID
    let aggregateDeviceID: AudioObjectID
    let outputDeviceID: AudioObjectID
    let outputDeviceName: String
    let outputDeviceUID: String
    let sampleRate: Double
    let bufferFrames: UInt32
    let channels: UInt32
    let isNonInterleaved: Bool
    let tapOnlyFallback: Bool
}

struct RecoveryEvent {
    let reason: String
    let rebuildMs: Double
    let firstCallbackMs: Double
    let newOutputName: String
    let newSampleRate: Double
    let succeeded: Bool
    let errorMessage: String?
}

enum CoreAudioHelper {
    static func getDefaultOutputDeviceID() -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &devID
        )
        return status == noErr ? devID : AudioObjectID(kAudioObjectUnknown)
    }

    static func getDeviceStringProperty(_ deviceID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let value = cfStr?.takeRetainedValue() else {
            return nil
        }
        return value as String
    }

    static func getUInt32Property(
        _ deviceID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func translateUIDToDevice(_ uid: String) -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID: CFString = uid as CFString
        var outDev = AudioObjectID(kAudioObjectUnknown)
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &outSize,
                &outDev
            )
        }
        return status == noErr ? outDev : AudioObjectID(kAudioObjectUnknown)
    }

    /// Core Audio deadlocks inside AudioDeviceStart if an aggregate device is nested inside
    /// another aggregate device. Unwrap aggregate/multi-output default devices to their clock subdevice.
    static func resolveClockSubDevice(_ deviceID: AudioObjectID) -> (id: AudioObjectID, uid: String?) {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return (AudioObjectID(kAudioObjectUnknown), nil)
        }
        if let transport = getUInt32Property(deviceID, selector: kAudioDevicePropertyTransportType),
           transport == kAudioDeviceTransportTypeAggregate {
            if let mainUID = getDeviceStringProperty(deviceID, selector: kAudioAggregateDevicePropertyMainSubDevice),
               !mainUID.isEmpty {
                let subID = translateUIDToDevice(mainUID)
                if subID != AudioObjectID(kAudioObjectUnknown) {
                    return (subID, mainUID)
                }
            }
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioAggregateDevicePropertyActiveSubDeviceList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var size: UInt32 = 0
            if AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 {
                let count = Int(size) / MemoryLayout<AudioObjectID>.size
                var subs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
                if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &subs) == noErr {
                    for subID in subs where subID != AudioObjectID(kAudioObjectUnknown) {
                        if let subUID = getDeviceStringProperty(subID, selector: kAudioDevicePropertyDeviceUID) {
                            return (subID, subUID)
                        }
                    }
                }
            }
        }
        let uid = getDeviceStringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID)
        return (deviceID, uid)
    }

    static func getBufferCount(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return UInt32(abl.count)
    }

    static func getNominalSampleRate(_ deviceID: AudioObjectID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 48000.0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        return (status == noErr && rate > 0) ? rate : 48000.0
    }

    static func getBufferFrameSize(_ deviceID: AudioObjectID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &frames)
        return status == noErr ? frames : 0
    }

    @discardableResult
    static func setBufferFrameSize(_ deviceID: AudioObjectID, desiredFrames: UInt32) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames = desiredFrames
        let size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &frames)
        return getBufferFrameSize(deviceID)
    }

    static func getStreamFormat(
        _ deviceID: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) -> AudioStreamBasicDescription? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &asbd)
        return status == noErr ? asbd : nil
    }

    static func getChannelCount(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + $1.mNumberChannels }
    }

    static func translatePIDToProcessObject(_ pid: pid_t) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var inPID = pid
        var outObj = AudioObjectID(kAudioObjectUnknown)
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &inPID,
            &outSize,
            &outObj
        )
        guard status == noErr, outObj != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        return outObj
    }

    static func listOutputDevices() -> [AudioDeviceInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id in
            let outCh = getChannelCount(id, scope: kAudioDevicePropertyScopeOutput)
            guard outCh > 0 else { return nil }
            let uid = getDeviceStringProperty(id, selector: kAudioDevicePropertyDeviceUID) ?? "<unknown>"
            let name = getDeviceStringProperty(id, selector: kAudioObjectPropertyName) ?? "<unnamed>"
            let sr = getNominalSampleRate(id)
            return AudioDeviceInfo(id: id, uid: uid, name: name, sampleRate: sr, outputChannels: outCh)
        }
    }
}

final class ProcessTapManager {
    private let ringBuffer: OpaquePointer
    private let desiredBufferFrames: UInt32
    private let excludeSelf: Bool
    private let logger: (String) -> Void
    private let onSampleRateChanged: ((Double) -> Void)?

    private let controlQueue = DispatchQueue(label: "com.lyrelight.spike.s1.tap-control")
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var watchedOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private(set) var rtContext: OpaquePointer?
    private(set) var sessionInfo: TapSessionInfo?
    private(set) var recoveryEvents: [RecoveryEvent] = []

    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceAliveListenerBlock: AudioObjectPropertyListenerBlock?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var watchdogTimer: DispatchSourceTimer?
    private var isSleeping = false
    private var isRecovering = false
    private var lastWatchdogCallbacks: UInt64 = 0
    private var staleTicks: Int = 0
    private var started = false

    init(
        ringBuffer: OpaquePointer,
        desiredBufferFrames: UInt32 = 256,
        excludeSelf: Bool = true,
        logger: @escaping (String) -> Void,
        onSampleRateChanged: ((Double) -> Void)? = nil
    ) {
        self.ringBuffer = ringBuffer
        self.desiredBufferFrames = desiredBufferFrames
        self.excludeSelf = excludeSelf
        self.logger = logger
        self.onSampleRateChanged = onSampleRateChanged
    }

    deinit {
        stop()
    }

    func start() throws -> TapSessionInfo {
        var result: Result<TapSessionInfo, Error>!
        controlQueue.sync {
            result = Result {
                let info = try self.createAndStartTapLocked()
                self.started = true
                self.installListenersLocked()
                self.startWatchdogLocked()
                return info
            }
        }
        return try result.get()
    }

    func stop() {
        controlQueue.sync {
            self.started = false
            self.stopWatchdogLocked()
            self.removeListenersLocked()
            self.teardownTapLocked()
        }
    }

    func snapshotRtStats() -> LyreRtSnapshot {
        var snap = LyreRtSnapshot()
        if let ctx = rtContext {
            lyre_rt_ctx_snapshot(ctx, &snap)
        }
        return snap
    }

    private func createAndStartTapLocked() throws -> TapSessionInfo {
        var excluded: [AudioObjectID] = []
        if excludeSelf, let selfObj = CoreAudioHelper.translatePIDToProcessObject(ProcessInfo.processInfo.processIdentifier) {
            excluded.append(selfObj)
        }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        tapDesc.name = "LyrelightS1ProcessTap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
            throw NSError(
                domain: "LyrelightS1",
                code: Int(tapStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: "AudioHardwareCreateProcessTap failed with OSStatus=\(tapStatus) (check System Audio Recording permission in System Settings > Privacy & Security)"
                ]
            )
        }

        let tapUUID = tapDesc.uuid.uuidString
        let outDevID = CoreAudioHelper.getDefaultOutputDeviceID()
        let outName = outDevID != AudioObjectID(kAudioObjectUnknown)
            ? (CoreAudioHelper.getDeviceStringProperty(outDevID, selector: kAudioObjectPropertyName) ?? "UnknownOutput")
            : "None (tap-only)"
        let clockSub = CoreAudioHelper.resolveClockSubDevice(outDevID)
        let outUID = clockSub.uid

        var aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LyrelightS1TapAggregate",
            kAudioAggregateDeviceUIDKey: "com.lyrelight.spike.s1.agg.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var tapOnlyFallback = true
        if let outUID {
            aggDict[kAudioAggregateDeviceMainSubDeviceKey] = outUID
            aggDict[kAudioAggregateDeviceSubDeviceListKey] = [
                [kAudioSubDeviceUIDKey: outUID]
            ]
            tapOnlyFallback = false
        }

        var newAggID = AudioObjectID(kAudioObjectUnknown)
        var aggStatus = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &newAggID)
        if aggStatus != noErr && !tapOnlyFallback {
            logger("aggregate_with_subdevice_failed status=\(aggStatus); retrying tap-only aggregate")
            aggDict.removeValue(forKey: kAudioAggregateDeviceMainSubDeviceKey)
            aggDict.removeValue(forKey: kAudioAggregateDeviceSubDeviceListKey)
            tapOnlyFallback = true
            aggStatus = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &newAggID)
        }

        guard aggStatus == noErr, newAggID != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(newTapID)
            throw NSError(
                domain: "LyrelightS1",
                code: Int(aggStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: "AudioHardwareCreateAggregateDevice failed with OSStatus=\(aggStatus)"
                ]
            )
        }

        let negotiatedFrames = CoreAudioHelper.setBufferFrameSize(newAggID, desiredFrames: desiredBufferFrames)
        let sr = CoreAudioHelper.getNominalSampleRate(newAggID)
        let inputFormat = CoreAudioHelper.getStreamFormat(newAggID, scope: kAudioDevicePropertyScopeInput)
        let channels = inputFormat?.mChannelsPerFrame ?? 2
        let isNonInterleaved = ((inputFormat?.mFormatFlags ?? 0) & kAudioFormatFlagIsNonInterleaved) != 0
        let aggInBufs = CoreAudioHelper.getBufferCount(newAggID, scope: kAudioDevicePropertyScopeInput)
        let subInBufs = (!tapOnlyFallback && clockSub.id != AudioObjectID(kAudioObjectUnknown))
            ? CoreAudioHelper.getBufferCount(clockSub.id, scope: kAudioDevicePropertyScopeInput)
            : 0
        let tapBufferOffset: UInt32 = (subInBufs < aggInBufs) ? subInBufs : 0

        guard let newCtx = lyre_rt_ctx_new(ringBuffer, channels, isNonInterleaved ? 1 : 0, tapBufferOffset) else {
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            throw NSError(
                domain: "LyrelightS1",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to allocate LyreRtContext"]
            )
        }

        var newIOProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcID(
            newAggID,
            lyre_rt_ioproc,
            UnsafeMutableRawPointer(newCtx),
            &newIOProcID
        )
        guard procStatus == noErr, let validProcID = newIOProcID else {
            lyre_rt_ctx_free(newCtx)
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            throw NSError(
                domain: "LyrelightS1",
                code: Int(procStatus),
                userInfo: [NSLocalizedDescriptionKey: "AudioDeviceCreateIOProcID failed with OSStatus=\(procStatus)"]
            )
        }

        let startStatus = AudioDeviceStart(newAggID, validProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(newAggID, validProcID)
            lyre_rt_ctx_free(newCtx)
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            throw NSError(
                domain: "LyrelightS1",
                code: Int(startStatus),
                userInfo: [NSLocalizedDescriptionKey: "AudioDeviceStart failed with OSStatus=\(startStatus)"]
            )
        }

        self.tapID = newTapID
        self.aggregateDeviceID = newAggID
        self.watchedOutputDeviceID = outDevID
        self.ioProcID = validProcID
        self.rtContext = newCtx
        self.lastWatchdogCallbacks = 0
        self.staleTicks = 0

        let info = TapSessionInfo(
            tapID: newTapID,
            aggregateDeviceID: newAggID,
            outputDeviceID: outDevID,
            outputDeviceName: outName,
            outputDeviceUID: outUID ?? "<none>",
            sampleRate: sr,
            bufferFrames: negotiatedFrames,
            channels: channels,
            isNonInterleaved: isNonInterleaved,
            tapOnlyFallback: tapOnlyFallback
        )
        self.sessionInfo = info
        self.onSampleRateChanged?(sr)
        installDeviceAliveListenerLocked()

        logger(
            "tap_started tapID=\(newTapID) aggID=\(newAggID) output=\"\(outName)\" sr=\(Int(sr)) bufferFrames=\(negotiatedFrames) ch=\(channels) nonInterleaved=\(isNonInterleaved) aggInBufs=\(aggInBufs) tapBufOffset=\(tapBufferOffset) tapOnly=\(tapOnlyFallback)"
        )
        return info
    }

    private func teardownTapLocked() {
        removeDeviceAliveListenerLocked()
        if let ctx = rtContext {
            lyre_rt_ctx_set_active(ctx, 0)
        }
        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown), let procID = ioProcID {
            _ = AudioDeviceStop(aggregateDeviceID, procID)
            _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
        }
        ioProcID = nil
        if let ctx = rtContext {
            lyre_rt_ctx_free(ctx)
            rtContext = nil
        }
        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        watchedOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
    }

    private func installListenersLocked() {
        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRecovery(reason: "default_output_changed")
        }
        defaultOutputListenerBlock = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddr,
            controlQueue,
            block
        )

        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.controlQueue.async {
                guard let self, self.started else { return }
                self.isSleeping = true
                self.logger("rl02_event will_sleep tearing_down_tap")
                self.teardownTapLocked()
            }
        }
        wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.controlQueue.async {
                guard let self, self.started else { return }
                self.isSleeping = false
                self.logger("rl02_event did_wake scheduling_recovery")
                self.performRecoveryLocked(reason: "system_wake")
            }
        }
    }

    private func installDeviceAliveListenerLocked() {
        guard watchedOutputDeviceID != AudioObjectID(kAudioObjectUnknown) else { return }
        var aliveAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRecovery(reason: "output_device_alive_changed")
        }
        deviceAliveListenerBlock = block
        AudioObjectAddPropertyListenerBlock(watchedOutputDeviceID, &aliveAddr, controlQueue, block)
    }

    private func removeDeviceAliveListenerLocked() {
        if watchedOutputDeviceID != AudioObjectID(kAudioObjectUnknown), let block = deviceAliveListenerBlock {
            var aliveAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(watchedOutputDeviceID, &aliveAddr, controlQueue, block)
        }
        deviceAliveListenerBlock = nil
    }

    private func removeListenersLocked() {
        removeDeviceAliveListenerLocked()
        if let block = defaultOutputListenerBlock {
            var defaultOutAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultOutAddr,
                controlQueue,
                block
            )
            defaultOutputListenerBlock = nil
        }
        let nc = NSWorkspace.shared.notificationCenter
        if let o = sleepObserver {
            nc.removeObserver(o)
            sleepObserver = nil
        }
        if let o = wakeObserver {
            nc.removeObserver(o)
            wakeObserver = nil
        }
    }

    private func startWatchdogLocked() {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.started, !self.isSleeping, !self.isRecovering else { return }
            let snap = self.snapshotRtStats()
            let outputRunning = self.watchedOutputDeviceID != AudioObjectID(kAudioObjectUnknown) &&
                (CoreAudioHelper.getUInt32Property(
                    self.watchedOutputDeviceID,
                    selector: kAudioDevicePropertyDeviceIsRunningSomewhere
                ) ?? 0) != 0
            if snap.callback_count == self.lastWatchdogCallbacks {
                if outputRunning {
                    self.staleTicks += 1
                    if self.staleTicks >= 3 {
                        self.staleTicks = 0
                        self.performRecoveryLocked(reason: "ioproc_stall_watchdog")
                    }
                } else {
                    self.staleTicks = 0
                }
            } else {
                self.lastWatchdogCallbacks = snap.callback_count
                self.staleTicks = 0
            }
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func stopWatchdogLocked() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func scheduleRecovery(reason: String) {
        controlQueue.async { [weak self] in
            guard let self, self.started, !self.isSleeping else { return }
            self.performRecoveryLocked(reason: reason)
        }
    }

    private func performRecoveryLocked(reason: String) {
        if isRecovering { return }
        isRecovering = true
        defer { isRecovering = false }

        let t0 = lyre_mach_now_ns()
        logger("rl02_recovery_start reason=\(reason)")
        teardownTapLocked()

        // Allow HAL routing a short settle window before rebuilding.
        usleep(120_000)

        var lastError: Error?
        var rebuiltInfo: TapSessionInfo?
        for attempt in 1...5 {
            do {
                rebuiltInfo = try createAndStartTapLocked()
                break
            } catch {
                lastError = error
                logger("rl02_recovery_retry attempt=\(attempt) error=\(error.localizedDescription)")
                usleep(UInt32(attempt) * 150_000)
            }
        }

        let rebuildMs = Double(lyre_mach_now_ns() - t0) / 1_000_000.0
        guard let info = rebuiltInfo else {
            let msg = lastError?.localizedDescription ?? "unknown error"
            logger("rl02_recovery_failed reason=\(reason) rebuild_ms=\(String(format: "%.1f", rebuildMs)) error=\(msg)")
            recoveryEvents.append(
                RecoveryEvent(
                    reason: reason,
                    rebuildMs: rebuildMs,
                    firstCallbackMs: -1,
                    newOutputName: "<failed>",
                    newSampleRate: 0,
                    succeeded: false,
                    errorMessage: msg
                )
            )
            return
        }

        // Wait up to 2.0s for the first live IOProc callback on the recovered aggregate device.
        var firstCbMs = -1.0
        let deadline = lyre_mach_now_ns() + 2_000_000_000
        while lyre_mach_now_ns() < deadline {
            let snap = snapshotRtStats()
            if snap.callback_count > 0 {
                firstCbMs = Double(lyre_mach_now_ns() - t0) / 1_000_000.0
                break
            }
            usleep(5_000)
        }

        let ok = firstCbMs >= 0
        logger(
            "rl02_recovery_complete reason=\(reason) ok=\(ok) rebuild_ms=\(String(format: "%.1f", rebuildMs)) first_cb_ms=\(String(format: "%.1f", firstCbMs)) output=\"\(info.outputDeviceName)\" sr=\(Int(info.sampleRate))"
        )
        recoveryEvents.append(
            RecoveryEvent(
                reason: reason,
                rebuildMs: rebuildMs,
                firstCallbackMs: firstCbMs,
                newOutputName: info.outputDeviceName,
                newSampleRate: info.sampleRate,
                succeeded: ok,
                errorMessage: ok ? nil : "no IOProc callback within 2000ms"
            )
        )
    }
}
