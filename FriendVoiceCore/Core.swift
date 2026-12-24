import Foundation
import AVFoundation

public enum CleanupMode: String, Codable { case clean, raw }

public struct DictationRecord: Codable, Identifiable {
    public var id = UUID()
    public var date = Date()
    public let rawText: String
    public let cleanText: String
    public let milliseconds: Double
}

public final class SharedSettings {
    public static let shared = SharedSettings()
    private let db = UserDefaults(suiteName: Bundle.main.infoDictionary!["APP_GROUP_ID"] as! String)!
    public var apiBaseURL: String {
        get { db.string(forKey: "base") ?? Bundle.main.infoDictionary?["API_BASE_URL_DEFAULT"] as? String ?? "" }
        set { db.set(newValue, forKey: "base") }
    }
    public var apiToken: String {
        get { db.string(forKey: "auth") ?? Bundle.main.infoDictionary?["API_TOKEN_DEFAULT"] as? String ?? "" }
        set { db.set(newValue, forKey: "auth") }
    }
    public var dictionary: [String] {
        get { db.stringArray(forKey: "words") ?? ["FriendX","Grok Bot","Codex","Day1","Polymarket"] }
        set { db.set(newValue, forKey: "words") }
    }
    public var cleanupMode: CleanupMode {
        get { CleanupMode(rawValue: db.string(forKey: "mode") ?? "") ?? .clean }
        set { db.set(newValue.rawValue, forKey: "mode") }
    }
    public var history: [DictationRecord] {
        get { (try? JSONDecoder().decode([DictationRecord].self, from: db.data(forKey: "history") ?? Data())) ?? [] }
        set { db.set(try? JSONEncoder().encode(Array(newValue.prefix(200))), forKey: "history") }
    }
    public var accessSeen: Bool {
        get { db.bool(forKey: "access") }
        set { db.set(newValue, forKey: "access") }
    }
    public func publish(_ record: DictationRecord) {
        var pending = record
        pending.date = Date()
        db.set(try? JSONEncoder().encode(pending), forKey: "pending")
    }
    public func consume() -> DictationRecord? {
        defer { db.removeObject(forKey: "pending") }
        guard let data = db.data(forKey: "pending"),
              let record = try? JSONDecoder().decode(DictationRecord.self, from: data),
              (0...60).contains(-record.date.timeIntervalSinceNow) else { return nil }
        return record
    }
}

public enum WAVEncoder {
    public static func encode(_ pcm: Data) -> Data {
        var data = Data()
        func tag(_ s: String) { data.append(contentsOf: s.utf8) }
        func number<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) }
        }
        tag("RIFF"); number(UInt32(36 + pcm.count)); tag("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(16000)); number(UInt32(32000)); number(UInt16(2)); number(UInt16(16))
        tag("data"); number(UInt32(pcm.count)); data.append(pcm)
        return data
    }
}

/// Encodes 16 kHz mono 16-bit PCM as AAC in an .m4a container (24 kbps).
/// About 10x smaller than WAV, so the upload finishes much faster on mobile networks.
public enum AACEncoder {
    public static func encode(_ pcm: Data) -> Data? {
        guard pcm.count >= 320 else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fv-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                         channels: 1, interleaved: false) else { return nil }
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.int16ChannelData else { return nil }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            if let base = raw.baseAddress { memcpy(channel[0], base, Int(frames) * 2) }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 24000,
        ]
        do {
            try autoreleasepool {
                let file = try AVAudioFile(forWriting: url, settings: settings,
                                           commonFormat: .pcmFormatInt16, interleaved: false)
                try file.write(from: buffer)
            } // file closed (moov atom written) before reading
            let data = try Data(contentsOf: url)
            return data.count > 64 ? data : nil
        } catch {
            return nil
        }
    }
}

public enum VoiceError: String, LocalizedError {
    case address = "请配置有效的 HTTPS 地址"
    case missing = "请先填写 Token"
    case auth = "认证失败，请检查 Token"
    case network = "网络连接失败或超时"
    case server = "服务端错误或返回格式异常"
    case empty = "没有录到语音"
    public var errorDescription: String? { rawValue }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum VoiceAPIClient {
    private static let settings = SharedSettings.shared
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 30
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()
    private static func request(_ path: String) throws -> URLRequest {
        guard let url = URL(string: settings.apiBaseURL), url.scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw VoiceError.address }
        var req = URLRequest(url: url.appending(path: path), timeoutInterval: 30)
        if !settings.apiToken.isEmpty {
            req.setValue("Bearer " + settings.apiToken, forHTTPHeaderField: "Authorization")
        }
        return req
    }
    private static func send(_ req: URLRequest) async throws -> Data {
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse else { throw VoiceError.network }
        if http.statusCode == 401 { throw VoiceError.auth }
        guard (200..<300).contains(http.statusCode) else { throw VoiceError.server }
        return data
    }
    public static func health() async throws { _ = try await send(request("health")) }

    private struct Reply: Decodable {
        struct Timing: Decodable { let total_ms: Double }
        let text: String
        let raw_text: String?
        let timing: Timing
    }
    private static func multipart(_ path: String, _ pcm: Data, _ language: String?) throws -> URLRequest {
        var req = try request(path)
        guard req.value(forHTTPHeaderField: "Authorization") != nil else { throw VoiceError.missing }
        let boundary = UUID().uuidString
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func line(_ s: String) { body.append(contentsOf: (s + "\r\n").utf8) }
        func part(_ name: String, _ value: String) {
            line("--" + boundary)
            line("Content-Disposition: form-data; name=\"\(name)\"")
            line(""); line(value)
        }
        part("dictionary", String(decoding: try JSONEncoder().encode(settings.dictionary), as: UTF8.self))
        part("mode", settings.cleanupMode.rawValue)
        if let language { part("language", language) }
        line("--" + boundary)
        if let aac = AACEncoder.encode(pcm) {
            line("Content-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"")
            line("Content-Type: audio/mp4"); line("")
            body.append(aac)
        } else {
            line("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"")
            line("Content-Type: audio/wav"); line("")
            body.append(WAVEncoder.encode(pcm))
        }
        line(""); line("--" + boundary + "--")
        req.httpBody = body
        return req
    }
    private static func post(_ req: URLRequest) async throws -> (Data, Int) {
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse else { throw VoiceError.network }
        return (data, http.statusCode)
    }
    public static func transcribe(_ pcm: Data, language: String? = nil) async throws -> DictationRecord {
        guard !pcm.isEmpty else { throw VoiceError.empty }
        // One round-trip: /api/v1/voice transcribes + cleans up in a single request.
        var (data, status) = try await post(multipart("api/v1/voice", pcm, language))
        if status == 404 || status == 405 {
            (data, status) = try await post(multipart("api/v1/transcribe", pcm, language))
        }
        if status == 401 { throw VoiceError.auth }
        guard (200..<300).contains(status) else { throw VoiceError.server }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              !reply.text.isEmpty else { throw VoiceError.server }
        let record = DictationRecord(rawText: reply.raw_text ?? "", cleanText: reply.text,
                                     milliseconds: reply.timing.total_ms)
        settings.history.insert(record, at: 0)
        return record
    }
}
