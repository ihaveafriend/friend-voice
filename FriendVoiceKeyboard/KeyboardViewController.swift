import SwiftUI
import UIKit
import WebKit
import FriendVoiceCore

private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
        super.init()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

private final class Panel: ObservableObject {
    enum Phase { case loading, idle, starting, live, busy, fallback }
    @Published var phase = Phase.loading
    @Published var status = "正在准备"
    @Published var seconds = 0
    @Published var levels = Array(repeating: 0.0, count: 80)
    @Published var undo: DictationRecord?
    @Published var visible = false
    @Published var globe = false
    @Published var returnLabel = "换行"
    var action: (String) -> Void = { _ in }
}

final class KeyboardViewController: UIInputViewController, WKUIDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private let panel = Panel()
    private let settings = SharedSettings.shared
    private let origin = URL(string: "https://friend-voice.invalid/")!
    private var web: WKWebView?
    private var timer: Timer?
    private var upload: Task<Void, Never>?
    private var pcm = Data()
    private var started = Date()
    private var generation = UUID()
    private var document: UUID?

    override func viewDidLoad() {
        super.viewDidLoad()
        panel.action = { [weak self] in self?.act($0) }
        let host = UIHostingController(rootView: KeyboardPanel(model: panel))
        addChild(host)
        host.view.backgroundColor = .clear
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0x14/255, alpha: 1) : UIColor(red: 0xD1/255, green: 0xD4/255, blue: 0xDB/255, alpha: 1) }
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        let height = view.heightAnchor.constraint(equalToConstant: 230)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([height, host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        host.didMove(toParent: self)
    }
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        if panel.globe != needsInputModeSwitchKey { panel.globe = needsInputModeSwitchKey }
        let label = Self.label(for: textDocumentProxy.returnKeyType)
        if panel.returnLabel != label { panel.returnLabel = label }
    }
    private static func label(for type: UIReturnKeyType?) -> String {
        switch type {
        case .send?: return "发送"
        case .search?, .google?, .yahoo?: return "搜索"
        case .go?: return "前往"
        case .done?: return "完成"
        case .next?: return "下一项"
        default: return "换行"
        }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        panel.visible = true
        guard hasFullAccess else { fallback("请在系统键盘设置允许完全访问"); return }
        settings.accessSeen = true
        loadPage()
        if let record = settings.consume() { insert(record) }
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        panel.visible = false
        generation = UUID()
        upload?.cancel()
        panel.undo = nil
        removePage()
    }
    deinit {
        upload?.cancel()
        DispatchQueue.main.async { [timer, web] in
            timer?.invalidate()
            KeyboardViewController.detach(web)
        }
    }

    private func removePage() {
        timer?.invalidate()
        pcm = Data()
        Self.detach(web)
        web = nil
    }

    private static func detach(_ web: WKWebView?) {
        web?.evaluateJavaScript("finishCapture('cancel')", completionHandler: nil)
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
        web?.removeFromSuperview()
    }
    private func loadPage() {
        removePage()
        panel.phase = .loading
        panel.status = "正在准备"
        guard let url = Bundle.main.url(forResource: "Capture", withExtension: "html"),
              let page = try? String(contentsOf: url, encoding: .utf8) else {
            fallback("录音页面不可用"); return
        }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(WeakMessageHandler(self), name: "capture")
        let w = WKWebView(frame: CGRect(x: 0,y: 0,width: 1,height: 1), configuration: config)
        w.alpha = 0.01
        w.isUserInteractionEnabled = false
        w.uiDelegate = self
        w.navigationDelegate = self
        view.insertSubview(w, at: 0)
        web = w
        w.loadHTMLString(page, baseURL: origin)
        DispatchQueue.main.asyncAfter(deadline: .now()+5) { [weak self, weak w] in
            guard let self, let w, self.web === w, self.panel.phase == .loading else { return }
            self.fallback("录音页面加载失败")
        }
    }
    private func fallback(_ message: String) {
        removePage()
        panel.phase = .fallback
        panel.status = message
    }
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let allowed = webView === web && frame.isMainFrame && origin.protocol == "https"
            && origin.host == self.origin.host && type == .microphone && panel.phase == .starting
        decisionHandler(allowed ? .grant : .deny)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === web else { return }
        if panel.phase == .busy { removePage(); return }
        loadPage()
        panel.status = "录音进程中断，请重试"
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web, web != nil, message.frameInfo.isMainFrame,
              let body = message.body as? [String:Any] else { return }
        if body["reason"] as? String == "ready" {
            panel.phase = .idle
            if panel.status == "正在准备" { panel.status = "就绪" }
            return
        }
        guard panel.phase == .starting || panel.phase == .live else { return }
        if let bytes = body["pcm"] as? String, let chunk = Data(base64Encoded: bytes) {
            pcm.append(chunk)
            panel.levels.removeFirst()
            panel.levels.append(body["level"] as? Double ?? 0)
            return
        }
        switch body["reason"] as? String {
        case "live":
            started = Date()
            panel.phase = .live
            panel.status = "录音中"
        case "done":
            timer?.invalidate()
            submit()
        default: fallback("录音中断或麦克风不可用，请检查权限")
        }
    }
    private func act(_ key: String) {
        let proxy = textDocumentProxy
        if key != "undo" { panel.undo = nil }
        switch key {
        case "record":
            guard panel.phase == .idle else { return }
            document = proxy.documentIdentifier
            panel.phase = .starting
            panel.status = "正在开启麦克风"
            panel.seconds = 0
            started = Date()
            web?.evaluateJavaScript("start();void 0") { [weak self] _, error in
                if error != nil, self?.panel.phase == .starting { self?.fallback("无法启动麦克风") }
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        case "done": web?.evaluateJavaScript("finishCapture()", completionHandler: nil)
        case "cancel": loadPage()
        case "open":
            panel.status = "若未跳转，请手动打开 Friend Voice 试说"
            let selector = NSSelectorFromString("openURL:options:completionHandler:")
            var next: UIResponder? = self
            while let item = next {
                if item.responds(to: selector), let imp = item.method(for: selector) {
                    typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                    unsafeBitCast(imp, to: Open.self)(item, selector, NSURL(string:"friendvoice://dictate")!, NSDictionary(), nil)
                    break
                }
                next = item.next
            }
        case "globe": advanceToNextInputMode()
        case "delete": proxy.deleteBackward()
        case "undo":
            defer { panel.undo = nil }
            guard let r = panel.undo, proxy.documentIdentifier == document,
                  proxy.documentContextBeforeInput?.hasSuffix(r.cleanText) == true else {
                panel.status = "无法确认光标位置"; return
            }
            for _ in r.cleanText { proxy.deleteBackward() }
            proxy.insertText(r.rawText)
            panel.status = "已恢复原文"
        default: proxy.insertText("\n")
        }
    }
    private func tick() {
        guard panel.phase == .live || panel.phase == .starting else { return }
        web?.evaluateJavaScript("beat()", completionHandler: nil)
        let elapsed = Int(-started.timeIntervalSinceNow)
        if panel.phase == .starting {
            if elapsed > 20 { fallback("开启麦克风超时") }
        } else {
            panel.seconds = elapsed
            if elapsed >= 120 { act("done") }
        }
    }
    private func submit() {
        panel.phase = .busy
        panel.status = "识别中…"
        let audio = pcm, id = generation
        pcm = Data()
        upload = Task { [weak self] in
            let result: Result<DictationRecord, Error>
            do { result = .success(try await VoiceAPIClient.transcribe(audio)) }
            catch { result = .failure(error) }
            guard let self, id == self.generation else { return }
            if self.web == nil { self.loadPage() } else { self.panel.phase = .idle }
            switch result {
            case .success(let r):
                guard self.document == self.textDocumentProxy.documentIdentifier else {
                    self.panel.status = "输入框已切换，请查看历史"; return
                }
                self.insert(r)
            case .failure(let error): self.panel.status = error.localizedDescription
            }
        }
    }
    private func insert(_ r: DictationRecord) {
        document = textDocumentProxy.documentIdentifier
        textDocumentProxy.insertText(r.cleanText)
        panel.status = "已插入"
        if !r.rawText.isEmpty && r.rawText != r.cleanText { panel.undo = r }
    }
}

private extension Color {
    static func fvHex(_ v: UInt32) -> Color {
        Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

private enum FVStyle {
    /// Keyboard backdrop: near-black in dark mode, native keyboard gray in light mode.
    static func backdrop(_ dark: Bool) -> Color { dark ? .fvHex(0x141414) : .fvHex(0xD1D4DB) }
    /// The wide voice capsule (screenshot: #323232).
    static func capsule(_ dark: Bool) -> Color { dark ? .fvHex(0x323232) : .fvHex(0xF7F7FA) }
    /// Round stop/cancel button inside the capsule (screenshot: #434344).
    static func stopCircle(_ dark: Bool) -> Color { dark ? .fvHex(0x434344) : .fvHex(0xE5E5EA) }
    static func stopSquare(_ dark: Bool) -> Color { dark ? .white : .fvHex(0x1C1C1E) }
    /// Vertical waveform bars (screenshot: #A1A1A7).
    static func bars(_ dark: Bool) -> Color { dark ? .fvHex(0xA1A1A7) : .fvHex(0x6C6C70) }
    /// Confirm / send-up arrow button (screenshot purple #6846BA).
    static let confirm = Color.fvHex(0x6846BA)
    /// Bottom row keys.
    static func key(_ dark: Bool) -> Color { dark ? .fvHex(0x2C2C2E) : .fvHex(0xF7F7FA) }
}

private struct KeyboardPanel: View {
    @ObservedObject var model: Panel
    @Environment(\.colorScheme) private var scheme
    private var live: Bool { model.phase == .live }
    private var dark: Bool { scheme == .dark }

    private var idleHint: String {
        switch model.phase {
        case .loading: return "正在准备…"
        case .starting: return "正在开启麦克风…"
        case .busy: return "转写中…"
        case .idle: return model.status == "就绪" || model.status == "正在准备" ? "点一下说话" : model.status
        default: return "点一下说话"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if model.phase == .fallback {
                fallbackCapsule
            } else {
                voiceCapsule
            }
            Spacer(minLength: 0)
            bottomRow
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FVStyle.backdrop(dark))
    }

    // MARK: Voice capsule

    private var voiceCapsule: some View {
        let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
        return ZStack {
            shape.fill(FVStyle.capsule(dark))
            if live {
                recordingContent
            } else {
                idleContent
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 86)
    }

    /// Idle / starting / busy: whole capsule is the button, centered "mic 点一下说话" pill.
    private var idleContent: some View {
        let busy = model.phase != .idle
        return Button { model.action("record") } label: {
            HStack(spacing: 0) {
                Capsule().fill(FVStyle.bars(dark).opacity(0.35)).frame(height: 2)
                HStack(spacing: 8) {
                    if busy {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "mic.fill").font(.system(size: 17, weight: .semibold))
                    }
                    Text(idleHint)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(height: 44)
                .background(Color.black, in: Capsule())
                .padding(.horizontal, 10)
                Capsule().fill(FVStyle.bars(dark).opacity(0.35)).frame(height: 2)
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .disabled(busy)
        .accessibilityLabel(Text("点一下说话"))
    }

    /// Recording: [stop circle] —— waveform bars —— [purple up-arrow confirm].
    private var recordingContent: some View {
        HStack(spacing: 12) {
            Button { model.action("cancel") } label: {
                ZStack {
                    Circle().fill(FVStyle.stopCircle(dark))
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(FVStyle.stopSquare(dark))
                        .frame(width: 15, height: 15)
                }
                .frame(width: 36, height: 36)
                .frame(width: 48, height: 60)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("取消录音"))

            WaveBars(levels: model.levels, color: FVStyle.bars(dark))
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .allowsHitTesting(false)

            Button { model.action("done") } label: {
                ZStack {
                    Circle().fill(FVStyle.confirm)
                    Image(systemName: "arrow.up")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 36, height: 36)
                .frame(width: 48, height: 60)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("完成并输入"))
        }
        .padding(.horizontal, 8)
    }

    private var fallbackCapsule: some View {
        VStack(spacing: 12) {
            Text(model.status)
                .font(.system(size: 14))
                .foregroundStyle(Color(uiColor: .secondaryLabel))
                .lineLimit(2).multilineTextAlignment(.center)
            Button { model.action("open") } label: {
                Text("去 Friend Voice 开启麦克风")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .frame(height: 44)
                    .background(Color.black, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 86)
    }

    // MARK: Bottom row

    private var bottomRow: some View {
        HStack(spacing: 10) {
            if model.globe {
                bottomKey("globe", "globe", "切换键盘")
            }
            Spacer(minLength: 0)
            bottomKey("delete", "delete.left", "删除").buttonRepeatBehavior(.enabled)
            Button { model.action("return") } label: {
                Text(model.returnLabel)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 20)
                    .frame(minWidth: 76, minHeight: 40)
                    .background(FVStyle.key(dark), in: Capsule())
                    .contentShape(Capsule())
            }
            .accessibilityLabel(Text("发送或换行"))
        }
        .frame(height: 40)
    }

    private func bottomKey(_ action: String, _ symbol: String, _ label: String) -> some View {
        Button { model.action(action) } label: {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(Color.primary)
                .frame(width: 54, height: 40)
                .background(FVStyle.key(dark), in: Capsule())
                .contentShape(Capsule())
        }
        .accessibilityLabel(Text(label))
    }
}

/// Monochrome vertical bars: newest level on the right, taller toward the middle.
private struct WaveBars: View {
    let levels: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let pitch: CGFloat = 4
            let barWidth: CGFloat = 2
            let count = max(1, Int(geo.size.width / pitch))
            let samples = Array(levels.suffix(count))
            let pad = max(0, count - samples.count)
            HStack(alignment: .center, spacing: pitch - barWidth) {
                ForEach(0..<count, id: \.self) { i in
                    let level = i < pad ? 0 : samples[i - pad]
                    let u = count > 1 ? Double(i) / Double(count - 1) : 0.5
                    let envelope = 0.35 + 0.65 * sin(Double.pi * u)
                    let h = 3 + CGFloat(min(1, level * 3.2) * envelope) * (geo.size.height - 3)
                    Capsule()
                        .fill(color)
                        .frame(width: barWidth, height: h)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.linear(duration: 0.08), value: samples)
        }
    }
}
