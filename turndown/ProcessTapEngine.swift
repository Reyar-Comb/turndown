import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

enum ProcessTapError: LocalizedError {
    case noProcessObjects
    case noDefaultOutputDevice
    case failedToCreateTap(OSStatus)
    case failedToCreateAggregateDevice(OSStatus)
    case failedToCreateIOProc(OSStatus)
    case failedToStartDevice(OSStatus)
    case failedToInitModel(String)

    var errorDescription: String? {
        switch self {
        case .noProcessObjects:
            return String(localized: "未找到目标应用的音频进程，请先在该应用中播放声音后再重试。")
        case .noDefaultOutputDevice:
            return String(localized: "未找到系统默认音频输出设备。")
        case .failedToCreateTap(let status):
            return String(localized: "创建音频抓取失败 (OSStatus \(status))。请检查“系统设置 → 隐私与安全性 → 录屏与系统录音”权限。")
        case .failedToCreateAggregateDevice(let status):
            return String(localized: "创建聚合音频设备失败 (OSStatus \(status))。")
        case .failedToCreateIOProc(let status):
            return String(localized: "注册音频回调失败 (OSStatus \(status))。")
        case .failedToStartDevice(let status):
            return String(localized: "启动音频处理流失败 (OSStatus \(status))。")
        case .failedToInitModel(let name):
            return String(localized: "加载模型 \(name) 失败，请确认模型文件已完整下载。")
        }
    }
}

/// Manages Core Audio Process Tap, Aggregate Device, and the real-time DSP worker thread.
nonisolated final class ProcessTapEngine: @unchecked Sendable {
    let parameters = AudioParameters()

    private let lifecycleQueue = DispatchQueue(label: "com.turndown.lifecycle")
    private let workerQueue = DispatchQueue(label: "com.turndown.dsp.worker", qos: .userInteractive)

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?

    private let isRunning = Atomic<Bool>(false)
    // 131072 floats = ~1.36s stereo @ 48kHz
    private let inputRing = AudioRingBuffer(minCapacity: 131072)
    private let outputRing = AudioRingBuffer(minCapacity: 131072)
    private var workSemaphore = DispatchSemaphore(value: 0)
    private let wakeupPending = Atomic<Bool>(false)

    private var deviceSampleRate: Double = 48000.0
    private var sepProcessor: OpaquePointer?
    private var activeModel: SeparatorModel = .deepFilter3

    // Pre-roll jitter buffer state, accessed only on the Core Audio IO thread
    private var isOutputPrimed: Bool = false
    private var targetPrefillSamples: Int = 0
    private var fadeInRemainingFrames: Int = 0
    private let fadeFrames: Int = 128 // ~2.7 ms smooth anti-click ramp

    private var ioInputScratch: UnsafeMutablePointer<Float>?
    private var ioOutputScratch: UnsafeMutablePointer<Float>?
    private var ioScratchCapacity: Int = 0

    deinit {
        stop()
    }

    func start(
        processObjectIDs: [AudioObjectID],
        model: SeparatorModel,
        modelPath: String?
    ) throws {
        try lifecycleQueue.sync {
            try startLocked(processObjectIDs: processObjectIDs, model: model, modelPath: modelPath)
        }
    }

    func stop() {
        lifecycleQueue.sync {
            stopLocked()
        }
    }

    private func startLocked(
        processObjectIDs: [AudioObjectID],
        model: SeparatorModel,
        modelPath: String?
    ) throws {
        stopLocked()

        guard !processObjectIDs.isEmpty else {
            throw ProcessTapError.noProcessObjects
        }

        // 1. Initialize selected AI separator + Rust Post-DSP
        let cParams = makeCParams(parameters.snapshot())
        let createdProc: OpaquePointer?
        if let modelPath {
            createdProc = modelPath.withCString { cPath in
                sep_create(model.rawValue, cPath, cParams)
            }
        } else {
            createdProc = sep_create(model.rawValue, nil, cParams)
        }

        guard let proc = createdProc else {
            throw ProcessTapError.failedToInitModel(model.title)
        }
        self.sepProcessor = proc
        self.activeModel = model

        do {
            // 2. Default output device UID
            let defaultOutputID = try getDefaultOutputDeviceID()
            let defaultOutputUID = try getDeviceUID(defaultOutputID)

            // 3. Create Core Audio Process Tap
            let tapDesc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
            tapDesc.uuid = UUID()
            tapDesc.name = "TurnDownProcessTap"
            tapDesc.isPrivate = true
            tapDesc.muteBehavior = .mutedWhenTapped

            var createdTapID: AudioObjectID = kAudioObjectUnknown
            let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
            guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
                throw ProcessTapError.failedToCreateTap(tapStatus)
            }
            self.tapID = createdTapID

            // 4. Create Private Aggregate Device combining Default Output + Tap
            let aggUID = "com.turndown.aggregate.\(UUID().uuidString)"
            let aggDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "TurnDown Aggregate",
                kAudioAggregateDeviceUIDKey: aggUID,
                kAudioAggregateDeviceMainSubDeviceKey: defaultOutputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: defaultOutputUID]
                ],
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey: true
                    ]
                ]
            ]

            var createdAggID: AudioObjectID = kAudioObjectUnknown
            let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
            guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
                throw ProcessTapError.failedToCreateAggregateDevice(aggStatus)
            }
            self.aggregateDeviceID = createdAggID

            // 5. Query nominal sample rate
            self.deviceSampleRate = getNominalSampleRate(createdAggID) ?? 48000.0

            // 6. Prepare ring buffers and pre-roll gate
            inputRing.reset()
            outputRing.reset()
            wakeupPending.store(false, ordering: .releasing)
            workSemaphore = DispatchSemaphore(value: 0)
            allocateIOScratch(frames: 4096)

            let prefillSeconds: Double
            switch model {
            case .deepFilter3: prefillSeconds = 0.035
            case .mossFormer2: prefillSeconds = 0.160
            }
            self.targetPrefillSamples = Int(deviceSampleRate * prefillSeconds) * 2
            self.isOutputPrimed = false
            self.fadeInRemainingFrames = 0

            // 7. Start DSP worker loop
            isRunning.store(true, ordering: .releasing)
            startDSPWorker()

            // 8. Register Core Audio IO callback
            var procID: AudioDeviceIOProcID?
            let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAggID, nil) {
                [weak self] _, inInputData, _, outOutputData, _ in
                self?.handleAudioIO(inInputData: inInputData, outOutputData: outOutputData)
            }
            guard ioStatus == noErr, let procID else {
                throw ProcessTapError.failedToCreateIOProc(ioStatus)
            }
            self.ioProcID = procID

            // 9. Start device
            let startStatus = AudioDeviceStart(createdAggID, procID)
            guard startStatus == noErr else {
                throw ProcessTapError.failedToStartDevice(startStatus)
            }
        } catch {
            stopLocked()
            throw error
        }
    }

    private func stopLocked() {
        isRunning.store(false, ordering: .releasing)
        workSemaphore.signal()

        if aggregateDeviceID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }

        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }

        // Wait for worker queue to exit cleanly before destroying SepProcessor
        workerQueue.sync {}

        if let sepProcessor {
            sep_destroy(sepProcessor)
            self.sepProcessor = nil
        }

        freeIOScratch()
        parameters.setTelemetry(.init())
    }

    // MARK: - Real-time Audio IO Callback

    private func handleAudioIO(
        inInputData: UnsafePointer<AudioBufferList>,
        outOutputData: UnsafeMutablePointer<AudioBufferList>
    ) {
        guard isRunning.load(ordering: .acquiring),
              let inScratch = ioInputScratch,
              let outScratch = ioOutputScratch else {
            zeroOutput(outOutputData)
            return
        }

        // 1. Capture tapped app audio into inputRing
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        if let firstBuf = inList.first, firstBuf.mData != nil {
            let frames = extractInterleavedStereo(from: inList, into: inScratch, maxFrames: ioScratchCapacity)
            if frames > 0 {
                inputRing.write(inScratch, count: frames * 2)
                if !wakeupPending.exchange(true, ordering: .acquiringAndReleasing) {
                    workSemaphore.signal()
                }
            }
        }

        // 2. Output processed audio with Pre-Roll Gate & smooth anti-click fades
        let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
        guard let firstOut = outList.first, firstOut.mData != nil else { return }

        let outChannels = Int(firstOut.mNumberChannels)
        let bytesPerSample = MemoryLayout<Float>.stride
        let outFrames: Int
        if outList.count == 1 && outChannels >= 2 {
            outFrames = Int(firstOut.mDataByteSize) / (bytesPerSample * outChannels)
        } else {
            outFrames = Int(firstOut.mDataByteSize) / bytesPerSample
        }

        let clampedFrames = min(outFrames, ioScratchCapacity)
        let neededSamples = clampedFrames * 2

        if !isOutputPrimed {
            if outputRing.availableToRead >= targetPrefillSamples {
                isOutputPrimed = true
                fadeInRemainingFrames = fadeFrames
            } else {
                zeroOutput(outOutputData)
                return
            }
        }

        let avail = outputRing.availableToRead
        if avail < neededSamples {
            // Smoothly fade out remaining samples on underrun and re-prime
            let got = outputRing.read(into: outScratch, count: avail)
            let gotFrames = got / 2
            let fadeOutLen = min(gotFrames, 64)
            let fadeStart = gotFrames - fadeOutLen
            if fadeOutLen > 0 {
                let inv = 1.0 / Float(fadeOutLen)
                for i in 0..<fadeOutLen {
                    let g = Float(fadeOutLen - 1 - i) * inv
                    let idx = (fadeStart + i) * 2
                    outScratch[idx] *= g
                    outScratch[idx + 1] *= g
                }
            }
            for i in got..<neededSamples {
                outScratch[i] = 0
            }
            isOutputPrimed = false
            fadeInRemainingFrames = 0
        } else {
            outputRing.read(into: outScratch, count: neededSamples)

            // Smooth fade-in after priming
            if fadeInRemainingFrames > 0 {
                let toFade = min(clampedFrames, fadeInRemainingFrames)
                let startStep = fadeFrames - fadeInRemainingFrames
                let inv = 1.0 / Float(fadeFrames)
                for i in 0..<toFade {
                    let g = Float(startStep + i + 1) * inv
                    outScratch[i * 2] *= g
                    outScratch[i * 2 + 1] *= g
                }
                fadeInRemainingFrames -= toFade
            }
        }

        writeInterleavedStereo(from: outScratch, frameCount: clampedFrames, into: outList)
    }

    private func extractInterleavedStereo(
        from list: UnsafeMutableAudioBufferListPointer,
        into dst: UnsafeMutablePointer<Float>,
        maxFrames: Int
    ) -> Int {
        let bytesPerSample = MemoryLayout<Float>.stride
        if list.count == 1 {
            let buf = list[0]
            guard let raw = buf.mData else { return 0 }
            let ch = max(1, Int(buf.mNumberChannels))
            let frames = min(Int(buf.mDataByteSize) / (bytesPerSample * ch), maxFrames)
            let src = raw.assumingMemoryBound(to: Float.self)
            if ch == 2 {
                dst.update(from: src, count: frames * 2)
            } else if ch == 1 {
                for f in 0..<frames {
                    let s = src[f]
                    dst[f * 2] = s
                    dst[f * 2 + 1] = s
                }
            } else {
                for f in 0..<frames {
                    dst[f * 2] = src[f * ch]
                    dst[f * 2 + 1] = src[f * ch + 1]
                }
            }
            return frames
        } else {
            guard let rawL = list[0].mData else { return 0 }
            let frames = min(Int(list[0].mDataByteSize) / bytesPerSample, maxFrames)
            let srcL = rawL.assumingMemoryBound(to: Float.self)
            let srcR = (list.count > 1 ? list[1].mData : list[0].mData)!.assumingMemoryBound(to: Float.self)
            for f in 0..<frames {
                dst[f * 2] = srcL[f]
                dst[f * 2 + 1] = srcR[f]
            }
            return frames
        }
    }

    private func writeInterleavedStereo(
        from src: UnsafePointer<Float>,
        frameCount: Int,
        into list: UnsafeMutableAudioBufferListPointer
    ) {
        if list.count == 1 {
            let buf = list[0]
            guard let raw = buf.mData else { return }
            let ch = max(1, Int(buf.mNumberChannels))
            let dst = raw.assumingMemoryBound(to: Float.self)
            if ch == 2 {
                dst.update(from: src, count: frameCount * 2)
            } else if ch == 1 {
                for f in 0..<frameCount {
                    dst[f] = 0.5 * (src[f * 2] + src[f * 2 + 1])
                }
            } else {
                for f in 0..<frameCount {
                    dst[f * ch] = src[f * 2]
                    dst[f * ch + 1] = src[f * 2 + 1]
                    for extra in 2..<ch {
                        dst[f * ch + extra] = 0
                    }
                }
            }
        } else {
            guard let rawL = list[0].mData else { return }
            let dstL = rawL.assumingMemoryBound(to: Float.self)
            let dstR = (list.count > 1 ? list[1].mData : nil)?.assumingMemoryBound(to: Float.self)
            for f in 0..<frameCount {
                dstL[f] = src[f * 2]
                dstR?[f] = src[f * 2 + 1]
            }
            if list.count > 2 {
                for c in 2..<list.count {
                    if let raw = list[c].mData {
                        memset(raw, 0, Int(list[c].mDataByteSize))
                    }
                }
            }
        }
    }

    private func zeroOutput(_ outOutputData: UnsafeMutablePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(outOutputData)
        for buf in list {
            if let data = buf.mData {
                memset(data, 0, Int(buf.mDataByteSize))
            }
        }
    }

    // MARK: - DSP Worker Thread

    private func startDSPWorker() {
        let sampleRate = self.deviceSampleRate
        guard let proc = self.sepProcessor else { return }

        let chunkFrames48k = max(480, Int(sep_chunk_frames(proc)))
        let chunkSamples48k = chunkFrames48k * 2
        let needsResample = abs(sampleRate - 48000.0) > 1.0
        let devChunkFrames = needsResample
            ? max(64, Int((Double(chunkFrames48k) * sampleRate / 48000.0).rounded()))
            : chunkFrames48k
        let devChunkSamples = devChunkFrames * 2
        let isFastModel = (self.activeModel == .deepFilter3)
        let sem = self.workSemaphore

        workerQueue.async { [weak self] in
            guard let self, let proc = self.sepProcessor else { return }

            var rawChunk = [Float](repeating: 0, count: devChunkSamples)
            var in48k = [Float](repeating: 0, count: chunkSamples48k)
            var out48k = [Float](repeating: 0, count: chunkSamples48k)
            var finalChunk = [Float](repeating: 0, count: devChunkSamples)
            var discardBuf = [Float](repeating: 0, count: devChunkSamples)

            var telemetryCounter = 0

            while self.isRunning.load(ordering: .acquiring) {
                if self.inputRing.availableToRead < devChunkSamples {
                    self.wakeupPending.store(false, ordering: .releasing)
                    if self.inputRing.availableToRead < devChunkSamples {
                        _ = sem.wait(timeout: .now() + .milliseconds(15))
                        continue
                    }
                }

                // Cap input backlog so latency never drifts upward
                let maxBacklogChunks = isFastModel ? 10 : 3
                while self.inputRing.availableToRead > devChunkSamples * maxBacklogChunks {
                    self.inputRing.read(into: &discardBuf, count: devChunkSamples)
                }

                let readCount = self.inputRing.read(into: &rawChunk, count: devChunkSamples)
                if readCount < devChunkSamples { continue }

                if needsResample {
                    Self.resampleStereoLinear(src: rawChunk, srcFrames: devChunkFrames, dst: &in48k, dstFrames: chunkFrames48k)
                } else {
                    in48k.withUnsafeMutableBufferPointer { dst in
                        rawChunk.withUnsafeBufferPointer { src in
                            dst.baseAddress!.update(from: src.baseAddress!, count: chunkSamples48k)
                        }
                    }
                }

                let cParams = self.makeCParams(self.parameters.snapshot())
                let t0 = CFAbsoluteTimeGetCurrent()
                let metrics = in48k.withUnsafeBufferPointer { inPtr in
                    out48k.withUnsafeMutableBufferPointer { outPtr in
                        sep_process_full(proc, inPtr.baseAddress!, outPtr.baseAddress!, UInt32(chunkFrames48k), cParams)
                    }
                }
                let inferMs = Float((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)

                if needsResample {
                    Self.resampleStereoLinear(src: out48k, srcFrames: chunkFrames48k, dst: &finalChunk, dstFrames: devChunkFrames)
                } else {
                    finalChunk.withUnsafeMutableBufferPointer { dst in
                        out48k.withUnsafeBufferPointer { src in
                            dst.baseAddress!.update(from: src.baseAddress!, count: chunkSamples48k)
                        }
                    }
                }

                finalChunk.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        self.outputRing.write(base, count: devChunkSamples)
                    }
                }

                telemetryCounter += 1
                let reportEvery = isFastModel ? 6 : 1
                if telemetryCounter >= reportEvery {
                    telemetryCounter = 0
                    self.parameters.setTelemetry(
                        AudioParameters.Telemetry(
                            inputRMS: min(1.0, metrics.input_rms * 3.5),
                            outputRMS: min(1.0, metrics.output_rms * 3.5),
                            estimatedSNR: metrics.estimated_snr,
                            isReceivingAudio: metrics.input_rms > 0.0005,
                            inferenceMs: inferMs
                        )
                    )
                }
            }
        }
    }

    private func makeCParams(_ v: AudioParameters.Values) -> SepRuntimeParams {
        SepRuntimeParams(
            is_bypassed: v.isBypassed ? 1 : 0,
            wet_mix: v.wetMix,
            atten_lim_db: v.attenLimitDB,
            pf_beta: v.postFilterBeta,
            vocal_gain_db: v.vocalGainDB,
            high_pass_hz: v.highPassHz,
            mid_only: v.midOnly ? 1 : 0,
            vocal_leveler: v.vocalLeveler ? 1 : 0
        )
    }

    private static func resampleStereoLinear(
        src: [Float],
        srcFrames: Int,
        dst: inout [Float],
        dstFrames: Int
    ) {
        guard srcFrames > 1, dstFrames > 0 else { return }
        let ratio = Float(srcFrames - 1) / Float(max(1, dstFrames - 1))
        for i in 0..<dstFrames {
            let pos = Float(i) * ratio
            let idx = Int(pos)
            let frac = pos - Float(idx)
            let next = min(idx + 1, srcFrames - 1)
            dst[i * 2] = src[idx * 2] * (1.0 - frac) + src[next * 2] * frac
            dst[i * 2 + 1] = src[idx * 2 + 1] * (1.0 - frac) + src[next * 2 + 1] * frac
        }
    }

    // MARK: - Scratch Memory & Core Audio Helpers

    private func allocateIOScratch(frames: Int) {
        freeIOScratch()
        ioScratchCapacity = frames
        ioInputScratch = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        ioOutputScratch = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
    }

    private func freeIOScratch() {
        ioInputScratch?.deallocate()
        ioInputScratch = nil
        ioOutputScratch?.deallocate()
        ioOutputScratch = nil
        ioScratchCapacity = 0
    }

    private func getDefaultOutputDeviceID() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.stride)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            throw ProcessTapError.noDefaultOutputDevice
        }
        return deviceID
    }

    private func getDeviceUID(_ deviceID: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.stride)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let uid = cfStr?.takeRetainedValue() else {
            throw ProcessTapError.noDefaultOutputDevice
        }
        return uid as String
    }

    private func getNominalSampleRate(_ deviceID: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 48000.0
        var size = UInt32(MemoryLayout<Float64>.stride)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return status == noErr ? rate : nil
    }
}
