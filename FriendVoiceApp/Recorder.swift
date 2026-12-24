import AVFoundation
import SwiftUI
import FriendVoiceCore

private final class PCMBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let converter: AVAudioConverter
    private let output: AVAudioFormat

    init?(_ format: AVAudioFormat) {
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else { return nil }
        self.converter = converter
        output = target
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength)*16000/buffer.format.sampleRate))+64
        guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
        var supplied = false
        let status = converter.convert(to: out, error: nil) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, let channel = out.int16ChannelData else { return }
        lock.lock()
        data.append(Data(bytes: channel[0], count: Int(out.frameLength)*2))
        lock.unlock()
    }
    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

@MainActor
final class Recorder: ObservableObject {
    @Published var active = false
    @Published var busy = false
    @Published var status = ""
    @Published var result = ""
    @Published var history = SharedSettings.shared.history
    private let engine = AVAudioEngine()
    private let session = AVAudioSession.sharedInstance()
    private var buffer: PCMBuffer?
    private var deadline: Task<Void,Never>?
    private var fallback = false
    private var requesting = false
    private var latest: DictationRecord?
    private var ticket = UUID()

    func start(fallback: Bool = false) async {
        guard !busy, !active else { return }
        busy = true
        let id = UUID()
        ticket = id
        requesting = true
        let allowed = await AVAudioApplication.requestRecordPermission()
        guard ticket == id else { return }
        requesting = false
        busy = false
        guard allowed else { status = "请在设置允许麦克风访问"; return }
        do {
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard let capture = PCMBuffer(format) else { throw VoiceError.empty }
            buffer = capture
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { samples, _ in
                capture.append(samples)
            }
            try engine.start()
            self.fallback = fallback
            active = true
            result = ""
            status = "录音中"
            deadline = Task {
                try? await Task.sleep(for: .seconds(120))
                if !Task.isCancelled { stop() }
            }
        } catch {
            releaseAudio()
            status = "麦克风不可用"
        }
    }
    private func releaseAudio() {
        deadline?.cancel()
        engine.stop()
        if buffer != nil { engine.inputNode.removeTap(onBus: 0) }
        buffer = nil
        active = false
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
    func interrupt() {
        ticket = UUID()
        if active { releaseAudio(); status = "录音已中断" }
        if requesting { requesting = false; busy = false }
    }
    func forward() {
        guard let latest else { return }
        SharedSettings.shared.publish(latest)
        status = "请在 60 秒内返回输入框"
    }
    func stop() {
        guard active, let capture = buffer else { return }
        releaseAudio()
        busy = true
        status = "正在转写"
        Task {
            defer { busy = false }
            do {
                let record = try await VoiceAPIClient.transcribe(capture.snapshot())
                latest = record
                if fallback { forward() }
                history = SharedSettings.shared.history
                result = record.cleanText
                if !fallback { status = "转写完成" }
            } catch { status = error.localizedDescription }
        }
    }
}
