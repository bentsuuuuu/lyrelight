import AppKit
import CoreAudio
import Foundation

struct TapSessionInfo: Sendable {
    var sampleRate: Double
    var channels: UInt32
}

/// Core Audio process tap + private aggregate. System audio only (FR-GL-01).
/// Kept off `Sendable` so Swift 6 region analysis does not enter the throwing
/// Core Audio setup path (`createAndStartLocked`).
final class ProcessTapSession {
    private let ring: OpaquePointer
    private let queue = DispatchQueue(label: "app.lyrelight.process-tap")
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var watchedOutputID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapContext: OpaquePointer?
    private var started = false
    private var sleeping = false
    private var recovering = false
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var deviceAliveListener: AudioObjectPropertyListenerBlock?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var watchdog: DispatchSourceTimer?
    private var lastCallbacks: UInt64 = 0
    private var staleTicks = 0
    var onSampleRateChanged: ((Double) -> Void)?
    var onPermission: ((SystemAudioPermission) -> Void)?

    init(ring: OpaquePointer) {
        self.ring = ring
    }

    deinit {
        stop()
    }

    func start() throws -> TapSessionInfo {
        var outcome: Result<TapSessionInfo, NSError>?
        queue.sync {
            do {
                let info = try createAndStartLocked()
                started = true
                installListenersLocked()
                startWatchdogLocked()
                outcome = .success(info)
            } catch let error as NSError {
                outcome = .failure(error)
            } catch {
                outcome = .failure(NSError(
                    domain: "app.lyrelight.tap",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
                ))
            }
        }
        switch outcome {
        case .success(let info):
            return info
        case .failure(let error):
            throw error
        case .none:
            throw NSError(
                domain: "app.lyrelight.tap",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Process tap start produced no result"]
            )
        }
    }

    func stop() {
        queue.sync {
            started = false
            stopWatchdogLocked()
            removeListenersLocked()
            teardownLocked()
        }
    }

    var isRunning: Bool {
        queue.sync { started && tapID != AudioObjectID(kAudioObjectUnknown) }
    }

    private func createAndStartLocked() throws -> TapSessionInfo {
        var excluded: [AudioObjectID] = []
        if let selfObj = CoreAudioQuery.processObject(pid: ProcessInfo.processInfo.processIdentifier) {
            excluded.append(selfObj)
        }
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        tapDesc.name = "LyrelightProcessTap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted
        let tapUID = tapDesc.uuid.uuidString

        var newTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTap)
        if tapStatus != noErr || newTap == AudioObjectID(kAudioObjectUnknown) {
            onPermission?(SystemAudioPermissionProbe.permission(fromTapStatus: tapStatus, started: false))
            throw NSError(
                domain: "app.lyrelight.tap",
                code: Int(tapStatus),
                userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateProcessTap failed (\(tapStatus))"]
            )
        }
        onPermission?(.allowed)

        let outDev = CoreAudioQuery.defaultOutputDevice()
        let clock = CoreAudioQuery.resolveClockSubDevice(outDev)
        let agg = NSMutableDictionary()
        agg[kAudioAggregateDeviceNameKey] = "LyrelightTapAggregate"
        agg[kAudioAggregateDeviceUIDKey] = "app.lyrelight.tap.\(UUID().uuidString)"
        agg[kAudioAggregateDeviceIsPrivateKey] = true
        agg[kAudioAggregateDeviceIsStackedKey] = false
        agg[kAudioAggregateDeviceTapAutoStartKey] = true
        agg[kAudioAggregateDeviceTapListKey] = [
            [
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true,
            ]
        ]
        var tapOnly = true
        if let uid = clock.uid {
            agg[kAudioAggregateDeviceMainSubDeviceKey] = uid
            agg[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: uid]]
            tapOnly = false
        }

        var newAgg = AudioObjectID(kAudioObjectUnknown)
        var aggStatus = AudioHardwareCreateAggregateDevice(agg, &newAgg)
        if aggStatus != noErr && !tapOnly {
            agg.removeObject(forKey: kAudioAggregateDeviceMainSubDeviceKey)
            agg.removeObject(forKey: kAudioAggregateDeviceSubDeviceListKey)
            tapOnly = true
            aggStatus = AudioHardwareCreateAggregateDevice(agg, &newAgg)
        }
        guard aggStatus == noErr, newAgg != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(newTap)
            throw NSError(
                domain: "app.lyrelight.tap",
                code: Int(aggStatus),
                userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateAggregateDevice failed (\(aggStatus))"]
            )
        }

        _ = CoreAudioQuery.setBufferFrameSize(newAgg, desired: 256)
        let sampleRate = CoreAudioQuery.nominalSampleRate(newAgg)
        let format = CoreAudioQuery.streamFormat(newAgg, scope: kAudioDevicePropertyScopeInput)
        let channels = format?.mChannelsPerFrame ?? 2
        let nonInterleaved = ((format?.mFormatFlags ?? 0) & kAudioFormatFlagIsNonInterleaved) != 0
        let aggIn = CoreAudioQuery.bufferCount(newAgg, scope: kAudioDevicePropertyScopeInput)
        let subIn = (!tapOnly && clock.id != AudioObjectID(kAudioObjectUnknown))
            ? CoreAudioQuery.bufferCount(clock.id, scope: kAudioDevicePropertyScopeInput)
            : 0
        let tapOffset: UInt32 = (subIn < aggIn) ? subIn : 0

        guard let ctx = lyrelight_tap_ctx_new(ring, channels, nonInterleaved ? 1 : 0, tapOffset) else {
            AudioHardwareDestroyAggregateDevice(newAgg)
            AudioHardwareDestroyProcessTap(newTap)
            throw NSError(domain: "app.lyrelight.tap", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to allocate tap context",
            ])
        }

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcID(newAgg, lyrelight_tap_ioproc, UnsafeMutableRawPointer(ctx), &procID)
        guard procStatus == noErr, let validProc = procID else {
            lyrelight_tap_ctx_free(ctx)
            AudioHardwareDestroyAggregateDevice(newAgg)
            AudioHardwareDestroyProcessTap(newTap)
            throw NSError(domain: "app.lyrelight.tap", code: Int(procStatus), userInfo: [
                NSLocalizedDescriptionKey: "AudioDeviceCreateIOProcID failed (\(procStatus))",
            ])
        }
        let startStatus = AudioDeviceStart(newAgg, validProc)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(newAgg, validProc)
            lyrelight_tap_ctx_free(ctx)
            AudioHardwareDestroyAggregateDevice(newAgg)
            AudioHardwareDestroyProcessTap(newTap)
            throw NSError(domain: "app.lyrelight.tap", code: Int(startStatus), userInfo: [
                NSLocalizedDescriptionKey: "AudioDeviceStart failed (\(startStatus))",
            ])
        }

        tapID = newTap
        aggregateID = newAgg
        watchedOutputID = outDev
        ioProcID = validProc
        tapContext = ctx
        lastCallbacks = 0
        staleTicks = 0
        onSampleRateChanged?(sampleRate)
        installDeviceAliveListenerLocked()
        return TapSessionInfo(sampleRate: sampleRate, channels: channels)
    }

    private func teardownLocked() {
        removeDeviceAliveListenerLocked()
        if let ctx = tapContext {
            lyrelight_tap_ctx_set_active(ctx, 0)
        }
        if aggregateID != AudioObjectID(kAudioObjectUnknown), let proc = ioProcID {
            _ = AudioDeviceStop(aggregateID, proc)
            _ = AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        ioProcID = nil
        if let ctx = tapContext {
            lyrelight_tap_ctx_free(ctx)
            tapContext = nil
        }
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        watchedOutputID = AudioObjectID(kAudioObjectUnknown)
    }

    private func installListenersLocked() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRecovery()
        }
        defaultOutputListener = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self, self.started else { return }
                self.sleeping = true
                self.teardownLocked()
            }
        }
        wakeObserver = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self, self.started else { return }
                self.sleeping = false
                self.recoverLocked()
            }
        }
    }

    private func installDeviceAliveListenerLocked() {
        guard watchedOutputID != AudioObjectID(kAudioObjectUnknown) else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRecovery()
        }
        deviceAliveListener = block
        AudioObjectAddPropertyListenerBlock(watchedOutputID, &addr, queue, block)
    }

    private func removeDeviceAliveListenerLocked() {
        if watchedOutputID != AudioObjectID(kAudioObjectUnknown), let block = deviceAliveListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(watchedOutputID, &addr, queue, block)
        }
        deviceAliveListener = nil
    }

    private func removeListenersLocked() {
        removeDeviceAliveListenerLocked()
        if let block = defaultOutputListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                queue,
                block
            )
            defaultOutputListener = nil
        }
        let nc = NSWorkspace.shared.notificationCenter
        if let observer = sleepObserver {
            nc.removeObserver(observer)
            sleepObserver = nil
        }
        if let observer = wakeObserver {
            nc.removeObserver(observer)
            wakeObserver = nil
        }
    }

    private func startWatchdogLocked() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.started, !self.sleeping, !self.recovering else { return }
            var snap = LyrelightTapSnapshot()
            if let ctx = self.tapContext {
                lyrelight_tap_ctx_snapshot(ctx, &snap)
            }
            let running = self.watchedOutputID != AudioObjectID(kAudioObjectUnknown)
                && (CoreAudioQuery.uint32(self.watchedOutputID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
            if snap.callback_count == self.lastCallbacks {
                if running {
                    self.staleTicks += 1
                    if self.staleTicks >= 3 {
                        self.staleTicks = 0
                        self.recoverLocked()
                    }
                } else {
                    self.staleTicks = 0
                }
            } else {
                self.lastCallbacks = snap.callback_count
                self.staleTicks = 0
            }
        }
        watchdog = timer
        timer.resume()
    }

    private func stopWatchdogLocked() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func scheduleRecovery() {
        queue.async { [weak self] in
            guard let self, self.started, !self.sleeping else { return }
            self.recoverLocked()
        }
    }

    private func recoverLocked() {
        if recovering { return }
        recovering = true
        defer { recovering = false }
        teardownLocked()
        usleep(120_000)
        for attempt in 1...5 {
            do {
                _ = try createAndStartLocked()
                return
            } catch {
                usleep(UInt32(attempt) * 150_000)
            }
        }
    }
}

enum CoreAudioQuery {
    static func defaultOutputDevice() -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &device
        )
        return status == noErr ? device : AudioObjectID(kAudioObjectUnknown)
    }

    static func stringProperty(_ device: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    static func uint32(
        _ device: AudioObjectID,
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
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func translateUID(_ uid: String) -> AudioObjectID {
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

    static func resolveClockSubDevice(_ device: AudioObjectID) -> (id: AudioObjectID, uid: String?) {
        guard device != AudioObjectID(kAudioObjectUnknown) else {
            return (AudioObjectID(kAudioObjectUnknown), nil)
        }
        if let transport = uint32(device, selector: kAudioDevicePropertyTransportType),
           transport == kAudioDeviceTransportTypeAggregate {
            if let mainUID = stringProperty(device, selector: kAudioAggregateDevicePropertyMainSubDevice),
               !mainUID.isEmpty {
                let sub = translateUID(mainUID)
                if sub != AudioObjectID(kAudioObjectUnknown) {
                    return (sub, mainUID)
                }
            }
        }
        return (device, stringProperty(device, selector: kAudioDevicePropertyDeviceUID))
    }

    static func bufferCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        return UInt32(UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).count)
    }

    static func nominalSampleRate(_ device: AudioObjectID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 48_000
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &rate)
        return (status == noErr && rate > 0) ? rate : 48_000
    }

    @discardableResult
    static func setBufferFrameSize(_ device: AudioObjectID, desired: UInt32) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames = desired
        _ = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
        return uint32(device, selector: kAudioDevicePropertyBufferFrameSize) ?? desired
    }

    static func streamFormat(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &asbd)
        return status == noErr ? asbd : nil
    }

    static func processObject(pid: pid_t) -> AudioObjectID? {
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
        guard status == noErr, outObj != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return outObj
    }
}
