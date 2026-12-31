import AVFoundation
import CoreAudio
import Foundation
import OSLog

/// Streams live microphone audio as mono PCM16LE chunks at the requested sample rate
/// (16 kHz for Gemini Live, 24 kHz for OpenAI Realtime) without waiting for sentence boundaries.
final class LiveAudioCapture: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.opendive.OpenDive", category: "LiveAudioCapture")

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var hasTap = false
    private var configObserver: NSObjectProtocol?
    private var generation = UUID()
    private var retryCount = 0

    func start(
        targetSampleRate: Double,
        deviceUID: String? = nil,
        onChunk: @escaping @Sendable (Data, Bool) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        stop()
        let gen = UUID()
        lock.withLock {
            generation = gen
            retryCount = 0
        }
        let preferredUID = deviceUID ?? UserDefaults.standard.string(forKey: "voiceInputDeviceID")

        AVAudioApplication.requestRecordPermission { [weak self] granted in
            guard let self else { return }
            guard self.lock.withLock({ self.generation == gen }) else { return }
            guard granted else {
                DispatchQueue.main.async { onError("请允许麦克风访问。") }
                return
            }
            DispatchQueue.main.async {
                guard self.lock.withLock({ self.generation == gen }) else { return }
                self.begin(targetSampleRate: targetSampleRate, deviceUID: preferredUID, generation: gen, onChunk: onChunk, onError: onError)
            }
        }
    }

    private func begin(
        targetSampleRate: Double,
        deviceUID: String?,
        generation gen: UUID,
        onChunk: @escaping @Sendable (Data, Bool) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        guard lock.withLock({ generation == gen }) else { return }
        teardown()

        let input = engine.inputNode
        CoreAudioInputDevice.apply(deviceUID: deviceUID, to: input)

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
            let attempt = lock.withLock { () -> Int in
                retryCount += 1
                return retryCount
            }
            if attempt <= 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.lock.withLock({ self.generation == gen }) else { return }
                    self.begin(targetSampleRate: targetSampleRate, deviceUID: deviceUID, generation: gen, onChunk: onChunk, onError: onError)
                }
                return
            }
            onError("当前麦克风不可用，请检查音频输入设备。")
            return
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            onError("无法初始化实时音频采样转换器。")
            return
        }

        // Accumulate ~100ms chunks before sending over WebSocket to balance latency & framing overhead.
        let targetChunkBytes = Int(targetSampleRate * 0.10) * 2
        let accumulator = PCMChunkAccumulator(chunkBytes: max(1600, targetChunkBytes))
        let ratio = targetSampleRate / inputFormat.sampleRate

        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self, self.lock.withLock({ self.generation == gen }) else { return }
            let outCapacity = max(256, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64)
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var error: NSError?
            var consumed = false
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, outBuffer.frameLength > 0, let channelData = outBuffer.int16ChannelData else { return }
            let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
            let chunk = Data(bytes: channelData[0], count: byteCount)
            for packet in accumulator.append(chunk) {
                let active = Self.isVoiced(pcm16: packet)
                onChunk(packet, active)
            }
        }
        lock.withLock { hasTap = true }

        engine.prepare()
        do {
            try engine.start()
            Self.logger.info("Started live PCM16 capture at \(Int(targetSampleRate)) Hz")
        } catch {
            stop()
            onError(error.localizedDescription)
            return
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.lock.withLock({ self.generation == gen }) else { return }
            let attempt = self.lock.withLock { () -> Int in
                self.retryCount += 1
                return self.retryCount
            }
            if attempt <= 2 {
                Self.logger.info("Live audio input configuration changed; restarting capture (attempt \(attempt)).")
                self.teardown()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
                    guard let self, self.lock.withLock({ self.generation == gen }) else { return }
                    self.begin(targetSampleRate: targetSampleRate, deviceUID: deviceUID, generation: gen, onChunk: onChunk, onError: onError)
                }
            } else {
                Self.logger.info("Live audio input configuration changed repeatedly; stopping capture.")
                self.stop()
                onError("音频输入设备发生变化，已停止实时语音。")
            }
        }
        lock.withLock { configObserver = observer }
    }

    private func teardown() {
        let (observer, hadTap) = lock.withLock { () -> (NSObjectProtocol?, Bool) in
            let o = configObserver
            let h = hasTap
            configObserver = nil
            hasTap = false
            return (o, h)
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if engine.isRunning {
            engine.stop()
        }
        if hadTap {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.reset()
    }

    func stop() {
        lock.withLock { generation = UUID() }
        teardown()
    }

    /// Reads mono PCM16LE samples safely regardless of `Data` alignment.
    private static func computeRMS(pcm16: Data) -> Double {
        let count = pcm16.count / 2
        guard count > 0 else { return 0 }
        var sumSq: Double = 0
        var samples = 0
        pcm16.withUnsafeBytes { raw in
            var i = 0
            while i < count {
                let sample = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                let v = Double(Int16(littleEndian: sample)) / 32768.0
                sumSq += v * v
                samples += 1
                i += 4
            }
        }
        guard samples > 0 else { return 0 }
        return sqrt(sumSq / Double(samples))
    }

    /// Normalized microphone energy in `0.0...1.0` for smooth live voice animations.
    static func normalizedLevel(pcm16: Data) -> Double {
        let rms = computeRMS(pcm16: pcm16)
        return min(1.0, sqrt(max(0.0, rms - 0.002) * 22.0))
    }

    /// Cheap RMS energy check on mono PCM16LE.
    static func isVoiced(pcm16: Data, threshold: Double = 0.012) -> Bool {
        computeRMS(pcm16: pcm16) > threshold
    }
}

private final class PCMChunkAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let chunkBytes: Int
    private var buffer = Data()
    private var readOffset = 0

    init(chunkBytes: Int) {
        self.chunkBytes = chunkBytes
    }

    func append(_ data: Data) -> [Data] {
        lock.withLock {
            buffer.append(data)
            var ready: [Data] = []
            while buffer.count - readOffset >= chunkBytes {
                let start = buffer.startIndex + readOffset
                let end = start + chunkBytes
                ready.append(Data(buffer[start..<end]))
                readOffset += chunkBytes
            }
            if readOffset > 0 && (readOffset >= buffer.count || readOffset >= chunkBytes * 4) {
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + readOffset))
                readOffset = 0
            }
            return ready
        }
    }
}

/// Low-latency streaming PCM16 24kHz audio output for realtime voice replies with instant barge-in flush.
/// Safely buffers odd trailing bytes and uses unaligned loads to prevent runtime traps or sample shifts.
final class LiveAudioOutput: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var started = false
    private var pendingByte: UInt8?
    private var configObserver: NSObjectProtocol?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    func enqueuePCM16_24k(_ incoming: Data) {
        guard !incoming.isEmpty else { return }
        lock.withLock {
            var data = incoming
            if let leftover = pendingByte {
                var combined = Data(capacity: 1 + data.count)
                combined.append(leftover)
                combined.append(data)
                data = combined
                pendingByte = nil
            }
            if data.count % 2 == 1 {
                pendingByte = data.removeLast()
            }
            let sampleCount = data.count / 2
            guard sampleCount > 0 else { return }

            if !started {
                setupGraphLocked()
            } else if !engine.isRunning {
                try? engine.start()
                player.play()
            }
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let dst = pcm.floatChannelData?[0] else { return }
            pcm.frameLength = AVAudioFrameCount(sampleCount)
            data.withUnsafeBytes { raw in
                for i in 0..<sampleCount {
                    let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                    dst[i] = Float(sample) / 32768.0
                }
            }
            player.scheduleBuffer(pcm, completionHandler: nil)
        }
    }

    private func setupGraphLocked() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try? engine.start()
        player.play()
        started = true
        if configObserver == nil {
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.lock.withLock {
                    guard self.started else { return }
                    self.player.stop()
                    self.engine.stop()
                    self.engine.prepare()
                    try? self.engine.start()
                    self.player.play()
                }
            }
        }
    }

    func flush() {
        lock.withLock {
            pendingByte = nil
            guard started else { return }
            player.stop()
            player.reset()
            player.play()
        }
    }

    func stop() {
        let observer: NSObjectProtocol? = lock.withLock {
            pendingByte = nil
            let o = configObserver
            configObserver = nil
            if started {
                player.stop()
                engine.stop()
                engine.detach(player)
                engine.reset()
                started = false
            }
            return o
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
