import SwiftUI
import AVFoundation
import FriendVoiceCore

@main
struct FriendVoiceApp: App {
    var body: some Scene { WindowGroup { Home() } }
}

private struct Home: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var recorder = Recorder()
    private let settings = SharedSettings.shared
    @State private var mic = false
    @State private var access = false
    @State private var words = SharedSettings.shared.dictionary
    @State private var word = ""
    @State private var base = SharedSettings.shared.apiBaseURL
    @State private var token = SharedSettings.shared.apiToken
    @State private var mode = SharedSettings.shared.cleanupMode
    @State private var connection = ""
    @State private var clearing = false
    private var configured: Bool { URL(string: base)?.scheme == "https" && !token.isEmpty }
    private func refresh() {
        mic = AVAudioApplication.shared.recordPermission == .granted
        access = settings.accessSeen
        recorder.history = settings.history
    }
    private func step(_ label: String, _ done: Bool) -> some View {
        Label(label, systemImage: done ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(done ? Color.green : Color.primary)
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(mic && access && configured ? "听写已就绪" : "请完成设置", systemImage: "waveform")
                        .font(.title2.bold())
                    Text(configured ? "服务配置已填写" : "请在下方填写服务地址和 Token")
                        .foregroundStyle(.secondary)
                }
                Section("开始使用") {
                    Button {
                        Task { _ = await AVAudioApplication.requestRecordPermission(); refresh() }
                    } label: { step("1  开启麦克风权限", mic) }
                    Button {
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                    } label: { step("2  添加键盘", access) }
                    step("3  允许完全访问", access)
                    Text("在设置 → 通用 → 键盘 → 键盘中添加 Friend Voice，点入开启完全访问。后两项按键盘上次成功访问标记。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("立即试说") {
                    Button(recorder.active ? "结束并转写" : "开始录音") {
                        if recorder.active { recorder.stop() }
                        else { Task { await recorder.start(); refresh() } }
                    }.disabled(recorder.busy)
                    if !recorder.status.isEmpty { Text(recorder.status) }
                    if !recorder.result.isEmpty {
                        Text(recorder.result).textSelection(.enabled)
                        Button("复制结果") { UIPasteboard.general.string = recorder.result }
                        Button("交给键盘插入") { recorder.forward() }
                    }
                }
                Section("设置") {
                    TextField("HTTPS 服务地址", text: $base).keyboardType(.URL)
                        .onChange(of: base) { settings.apiBaseURL = base.trimmingCharacters(in: .whitespacesAndNewlines) }
                    SecureField("Token", text: $token)
                        .onChange(of: token) { settings.apiToken = token.trimmingCharacters(in: .whitespacesAndNewlines) }
                    Picker("模式", selection: $mode) {
                        Text("AI 顺句").tag(CleanupMode.clean)
                        Text("原文直出").tag(CleanupMode.raw)
                    }.pickerStyle(.segmented).onChange(of: mode) { settings.cleanupMode = mode }
                    Button("测试连接") {
                        Task {
                            connection = "连接中"
                            do { try await VoiceAPIClient.health(); connection = "服务可达" }
                            catch { connection = error.localizedDescription }
                        }
                    }
                    if !connection.isEmpty { Text(connection) }
                }.autocorrectionDisabled().textInputAutocapitalization(.never)
                Section("自定义词典") {
                    HStack {
                        TextField("新词", text: $word)
                        Button("添加") {
                            let value = word.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !value.isEmpty && !words.contains(value) { words.append(value) }
                            word = ""
                        }
                    }
                    ForEach(words, id: \.self) { Text($0) }.onDelete { words.remove(atOffsets: $0) }
                }.onChange(of: words) { settings.dictionary = words }
                Section("最近听写") {
                    ForEach(recorder.history) { r in
                        DisclosureGroup {
                            Text("原文\n" + r.rawText)
                            Text("整理后\n" + r.cleanText)
                            Text("\(r.date.formatted()) · \(Int(r.milliseconds)) ms").font(.caption)
                        } label: {
                            HStack {
                                Text(r.cleanText).lineLimit(2)
                                Spacer()
                                Button { UIPasteboard.general.string = r.cleanText } label: {
                                    Image(systemName: "doc.on.doc")
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                    Button("清空历史", role: .destructive) { clearing = true }
                        .confirmationDialog("清空所有听写记录？", isPresented: $clearing) {
                            Button("清空", role: .destructive) { settings.history = []; recorder.history = [] }
                        }
                }
            }
            .navigationTitle("Friend Voice")
            .onAppear { refresh() }
            .onChange(of: phase) {
                if phase == .active { refresh() }
                if phase == .background { recorder.interrupt() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
                recorder.interrupt()
            }
            .onOpenURL { url in
                if url.scheme == "friendvoice", url.host == "dictate" {
                    Task { await recorder.start(fallback: true); refresh() }
                }
            }
        }
    }
}
