import AudioToolbox
import CoreAudio
import Foundation
import os
import Synchronization

/// Real-time system audio capture engine powered by macOS CoreAudio Process Tap
/// (`AudioHardwareCreateProcessTap` / `CATapDescription`, macOS 14.4+).
///
/// Captures a non-intrusive, unmuted tap of all system output audio at native hardware rate
/// (~48 kHz, ~5.3 ms buffer target) with zero virtual audio drivers, pushing mono Float32
/// frames into a lock-free SPSC ring buffer directly from the CoreAudio HAL I/O callback.
final class SystemAudioTapEngine: @unchecked Sendable {

    enum TapError: Error, LocalizedError {
        case noDefaultOutputDevice
        case failedToReadDeviceUID(OSStatus)
        case permissionDenied(OSStatus)
        case tapCreationFailed(OSStatus)
        case aggregateDeviceCreationFailed(OSStatus)
        case ioProcCreationFailed(OSStatus)
        case deviceStartFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .noDefaultOutputDevice:
                return "No default audio output device found."
            case .failedToReadDeviceUID(let status):
                return "Unable to query default output device UID (OSStatus \(status))."
            case .permissionDenied:
                return "System Audio Recording permission is required in System Settings → Privacy & Security."
            case .tapCreationFailed(let status):
                return "CoreAudio Process Tap failed to initialize (OSStatus \(status))."
            case .aggregateDeviceCreationFailed(let status):
                return "Failed to create CoreAudio aggregate tap device (OSStatus \(status))."
            case .ioProcCreationFailed(let status):
                return "Failed to attach real-time CoreAudio I/O callback (OSStatus \(status))."
            case .deviceStartFailed(let status):
                return "Failed to start CoreAudio tap stream (OSStatus \(status))."
            }
        }
    }

    // MARK: - Public Outputs

    let ringBuffer: LockFreeRingBuffer
    var onStateChange: (@Sendable (AudioCaptureState) -> Void)?
    var onSampleRateChange: (@Sendable (Double) -> Void)?
    /// Wait-free notification fired directly from the CoreAudio HAL I/O thread after writing samples.
    var onAudioWritten: (@Sendable () -> Void)?

    // MARK: - Private CoreAudio State

    private let lifecycleQueue = DispatchQueue(label: "com.tapticexcursion.audio-tap.lifecycle", qos: .userInitiated)
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var isRunning: Bool = false
    private var currentSampleRate: Double = 48_000.0

    // Pre-allocated real-time scratch buffer (no allocation inside CoreAudio IOProc).
    private let scratchCapacity: Int = 8192
    private let scratchMonoBuffer: UnsafeMutablePointer<Float>

    private final class SignalActivityTracker: @unchecked Sendable {
        let hasEverReceivedNonSilentAudio = Atomic<Bool>(false)
        let lastNonSilentUptimeNs = Atomic<UInt64>(0)
        let lastCallbackUptimeNs = Atomic<UInt64>(0)
    }

    // Lock-free signal activity tracking updated from the real-time audio thread.
    private let signalActivity = SignalActivityTracker()

    // MARK: - Init / Deinit

    init(ringBuffer: LockFreeRingBuffer = LockFreeRingBuffer(minimumCapacity: 16_384)) {
        self.ringBuffer = ringBuffer
        self.scratchMonoBuffer = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)
        self.scratchMonoBuffer.initialize(repeating: 0, count: scratchCapacity)
    }

    deinit {
        stopSync()
        scratchMonoBuffer.deinitialize(count: scratchCapacity)
        scratchMonoBuffer.deallocate()
    }

    // MARK: - Control API

    var activeSampleRate: Double {
        currentSampleRate
    }

    /// Evaluates current live signal activity (active vs listening-silent) using lock-free timestamps.
    func evaluateLiveSignalState() -> AudioCaptureState? {
        guard isRunning else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        let lastActive = signalActivity.lastNonSilentUptimeNs.load(ordering: .relaxed)
        if lastActive > 0, now >= lastActive, (now - lastActive) < 1_000_000_000 {
            return .active
        }
        return .listeningSilent(everReceivedAudio: signalActivity.hasEverReceivedNonSilentAudio.load(ordering: .relaxed))
    }

    func start() {
        lifecycleQueue.async { [weak self] in
            self?.startSync()
        }
    }

    func stop() {
        lifecycleQueue.async { [weak self] in
            self?.stopSync()
        }
    }

    // MARK: - CoreAudio Tap Setup & Teardown

    private func startSync() {
        if isRunning { return }
        onStateChange?(.starting)

        do {
            try setupTapAndAggregateDevice()
            installDefaultOutputChangeListener()
            isRunning = true
            onStateChange?(.listeningSilent(everReceivedAudio: signalActivity.hasEverReceivedNonSilentAudio.load(ordering: .relaxed)))
        } catch let error as TapError {
            teardownAudioObjects()
            switch error {
            case .permissionDenied:
                onStateChange?(.permissionDenied)
            default:
                onStateChange?(.error(error.localizedDescription))
            }
        } catch {
            teardownAudioObjects()
            onStateChange?(.error(error.localizedDescription))
        }
    }

    private func stopSync() {
        removeDefaultOutputChangeListener()
        teardownAudioObjects()
        isRunning = false
        onStateChange?(.stopped)
    }

    private func restartForOutputDeviceChange() {
        guard isRunning else { return }
        teardownAudioObjects()
        do {
            try setupTapAndAggregateDevice()
            onStateChange?(.listeningSilent(everReceivedAudio: signalActivity.hasEverReceivedNonSilentAudio.load(ordering: .relaxed)))
        } catch let error as TapError {
            teardownAudioObjects()
            isRunning = false
            switch error {
            case .permissionDenied:
                onStateChange?(.permissionDenied)
            default:
                onStateChange?(.error(error.localizedDescription))
            }
        } catch {
            teardownAudioObjects()
            isRunning = false
            onStateChange?(.error(error.localizedDescription))
        }
    }

    private func setupTapAndAggregateDevice() throws {
        ringBuffer.reset()
        signalActivity.lastNonSilentUptimeNs.store(0, ordering: .relaxed)
        signalActivity.lastCallbackUptimeNs.store(0, ordering: .relaxed)

        // 1. Identify current default system output device and its UID.
        let defaultOutputID = try readDefaultOutputDeviceID()
        let outputUID = try readDeviceUID(deviceID: defaultOutputID)
        let subDeviceInputBufferCount = readInputBufferCount(deviceID: defaultOutputID)

        // 2. Exclude our own process object (if registered with CoreAudio) to keep the tap clean.
        var excludedProcesses: [AudioObjectID] = []
        if let selfProcessObject = translatePIDToProcessObject(pid: getpid()),
           selfProcessObject != AudioObjectID(kAudioObjectUnknown) {
            excludedProcesses.append(selfProcessObject)
        }

        // 3. Create unmuted stereo global CoreAudio Process Tap (keeps built-in speakers playing normally).
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        tapDescription.name = "Taptic Excursion System Tap"
        tapDescription.uuid = UUID()
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .unmuted

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            if isLikelyPermissionError(tapStatus) {
                throw TapError.permissionDenied(tapStatus)
            }
            throw TapError.tapCreationFailed(tapStatus)
        }
        self.tapID = createdTapID

        // 4. Query tap stream format (sample rate, channels, PCM flags) and tap UID.
        let tapFormat = readTapFormat(tapID: createdTapID)
        let detectedSampleRate = (tapFormat?.mSampleRate ?? 0) > 8_000 ? tapFormat!.mSampleRate : 48_000.0
        self.currentSampleRate = detectedSampleRate
        onSampleRateChange?(detectedSampleRate)

        let tapUID = readTapUID(tapID: createdTapID) ?? tapDescription.uuid.uuidString

        // 5. Create private aggregate device combining default output clock + process tap input.
        let aggregateUID = "com.tapticexcursion.aggregate.\(UUID().uuidString)"
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Taptic Excursion Tap Device",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: outputUID
                ]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: false,
                    kAudioSubTapUIDKey: tapUID
                ]
            ]
        ]

        var createdAggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &createdAggregateID)
        guard aggStatus == noErr, createdAggregateID != AudioObjectID(kAudioObjectUnknown) else {
            throw TapError.aggregateDeviceCreationFailed(aggStatus)
        }
        self.aggregateDeviceID = createdAggregateID

        // 6. Request minimum low-latency buffer frame size (~64 frames = 1.33 ms at 48 kHz; clamped to device range).
        configureLowLatencyBufferSize(deviceID: createdAggregateID, desiredFrames: 64)

        // 7. Attach real-time CoreAudio I/O proc directly on HAL thread (nil queue).
        let skipInputBuffers = subDeviceInputBufferCount
        let monoScratch = self.scratchMonoBuffer
        let maxScratch = self.scratchCapacity
        let buffer = self.ringBuffer
        let activity = self.signalActivity
        let notifyAudioWritten = self.onAudioWritten

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAggregateID, nil) {
            _, inInputData, _, _, _ in

            activity.lastCallbackUptimeNs.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)

            let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let totalBuffers = bufferList.count
            guard totalBuffers > 0 else { return }

            let startIndex = skipInputBuffers < totalBuffers ? skipInputBuffers : 0
            let tapBufferCount = totalBuffers - startIndex
            guard tapBufferCount > 0 else { return }

            let firstBuffer = bufferList[startIndex]
            let channelsInFirst = max(1, Int(firstBuffer.mNumberChannels))
            guard let firstRaw = firstBuffer.mData, firstBuffer.mDataByteSize > 0 else { return }

            let frameCount: Int
            var peakAbs: Float = 0.0

            if tapBufferCount == 1 {
                // Interleaved Float32 (mono, stereo, or multi-channel)
                let totalFloats = Int(firstBuffer.mDataByteSize) / MemoryLayout<Float>.size
                frameCount = min(maxScratch, totalFloats / channelsInFirst)
                guard frameCount > 0 else { return }

                let samples = firstRaw.assumingMemoryBound(to: Float.self)
                if channelsInFirst == 1 {
                    for i in 0..<frameCount {
                        let s = samples[i]
                        monoScratch[i] = s
                        let a = abs(s)
                        if a > peakAbs { peakAbs = a }
                    }
                } else {
                    let invChannels = 1.0 / Float(channelsInFirst)
                    for i in 0..<frameCount {
                        let base = i * channelsInFirst
                        var sum: Float = 0.0
                        for ch in 0..<channelsInFirst {
                            sum += samples[base + ch]
                        }
                        let mono = sum * invChannels
                        monoScratch[i] = mono
                        let a = abs(mono)
                        if a > peakAbs { peakAbs = a }
                    }
                }
            } else {
                // Non-interleaved Float32 (one buffer per channel)
                let samplesPerBuf = Int(firstBuffer.mDataByteSize) / MemoryLayout<Float>.size
                frameCount = min(maxScratch, samplesPerBuf)
                guard frameCount > 0 else { return }

                let invBuffers = 1.0 / Float(tapBufferCount)
                for i in 0..<frameCount {
                    monoScratch[i] = 0.0
                }
                for b in startIndex..<totalBuffers {
                    let audioBuf = bufferList[b]
                    guard let raw = audioBuf.mData else { continue }
                    let count = min(frameCount, Int(audioBuf.mDataByteSize) / MemoryLayout<Float>.size)
                    let ptr = raw.assumingMemoryBound(to: Float.self)
                    for i in 0..<count {
                        monoScratch[i] += ptr[i] * invBuffers
                    }
                }
                for i in 0..<frameCount {
                    let a = abs(monoScratch[i])
                    if a > peakAbs { peakAbs = a }
                }
            }

            if peakAbs > 1e-5 {
                activity.hasEverReceivedNonSilentAudio.store(true, ordering: .relaxed)
                activity.lastNonSilentUptimeNs.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
            }

            let written = buffer.write(from: monoScratch, count: frameCount)
            if written > 0 {
                notifyAudioWritten?()
            }
        }

        guard procStatus == noErr, let procID else {
            throw TapError.ioProcCreationFailed(procStatus)
        }
        self.ioProcID = procID

        let startStatus = AudioDeviceStart(createdAggregateID, procID)
        guard startStatus == noErr else {
            if isLikelyPermissionError(startStatus) {
                throw TapError.permissionDenied(startStatus)
            }
            throw TapError.deviceStartFailed(startStatus)
        }
    }

    private func teardownAudioObjects() {
        if let procID = ioProcID, aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioDeviceStop(aggregateDeviceID, procID)
            _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
        }
        ioProcID = nil

        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)

        if tapID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: - Default Output Change Listener

    private func installDefaultOutputChangeListener() {
        guard defaultOutputListenerBlock == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restartForOutputDeviceChange()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            lifecycleQueue,
            block
        )
        if status == noErr {
            defaultOutputListenerBlock = block
        }
    }

    private func removeDefaultOutputChangeListener() {
        guard let block = defaultOutputListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            lifecycleQueue,
            block
        )
        defaultOutputListenerBlock = nil
    }

    // MARK: - CoreAudio Property Helpers

    private func readDefaultOutputDeviceID() throws -> AudioObjectID {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
            throw TapError.noDefaultOutputDevice
        }
        return deviceID
    }

    private func readDeviceUID(deviceID: AudioObjectID) throws -> String {
        var uidRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uidRef)
        guard status == noErr, let uid = uidRef?.takeRetainedValue() as String? else {
            throw TapError.failedToReadDeviceUID(status)
        }
        return uid
    }

    private func readTapUID(tapID: AudioObjectID) -> String? {
        var uidRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &uidRef)
        guard status == noErr else { return nil }
        return uidRef?.takeRetainedValue() as String?
    }

    private func readTapFormat(tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        return status == noErr ? format : nil
    }

    private func readInputBufferCount(deviceID: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawBuffer) == noErr else {
            return 0
        }
        let listPtr = rawBuffer.assumingMemoryBound(to: AudioBufferList.self)
        return Int(listPtr.pointee.mNumberBuffers)
    }

    private func translatePIDToProcessObject(pid: pid_t) -> AudioObjectID? {
        var mutablePID = pid
        var processObject = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePID,
            &size,
            &processObject
        )
        return status == noErr ? processObject : nil
    }

    private func configureLowLatencyBufferSize(deviceID: AudioObjectID, desiredFrames: UInt32) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return }
        var isSettable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr, isSettable.boolValue else {
            return
        }

        // Clamp desired frames to the device's supported [min, max] buffer frame range.
        var clampedFrames = desiredFrames
        var rangeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var range = AudioValueRange()
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        if AudioObjectHasProperty(deviceID, &rangeAddress),
           AudioObjectGetPropertyData(deviceID, &rangeAddress, 0, nil, &rangeSize, &range) == noErr,
           range.mMinimum > 0, range.mMaximum >= range.mMinimum {
            let minFrames = UInt32(range.mMinimum.rounded(.up))
            let maxFrames = UInt32(range.mMaximum.rounded(.down))
            clampedFrames = min(maxFrames, max(minFrames, desiredFrames))
        }

        _ = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &clampedFrames
        )
    }

    private func isLikelyPermissionError(_ status: OSStatus) -> Bool {
        // Common TCC / audio capture denied status codes across macOS 14.4 - 26.
        // -66748 = kAudioHardwarePermissionsError / TCC denial; 'nope' = kAudioHardwareIllegalOperationError.
        status == kAudioHardwareIllegalOperationError
            || status == OSStatus(-66748)
            || status == OSStatus(560947818) // '!per'
    }
}
