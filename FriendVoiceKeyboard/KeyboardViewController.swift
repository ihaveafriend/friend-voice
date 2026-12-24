import SwiftUI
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
    @Published var levels = Array(repeating: 0.0, count: 19)
    @Published var undo: DictationRecord?
    @Published var visible = false
    @Published var globe = false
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
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        let height = view.heightAnchor.constraint(equalToConstant: 124)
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
        panel.status = settings.cleanupMode == .clean ? "AI 整理中" : "转写中"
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

private struct KeyboardPanel: View {
    @ObservedObject var model: Panel
    @Environment(\.colorScheme) private var scheme
    private var live: Bool { model.phase == .live }
    private var dark: Bool { scheme == .dark }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        ZStack {
            Button {
                model.action(live ? "done" : "record")
            } label: {
                Color.clear.contentShape(shape)
            }
            .accessibilityLabel(Text(live ? "完成录音" : "开始录音"))
            .disabled(!live && model.phase != .idle)

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(model.status).foregroundStyle(.secondary).allowsHitTesting(false)
                    if live {
                        Text(String(format: "%02d:%02d", model.seconds / 60, model.seconds % 60))
                            .monospacedDigit().allowsHitTesting(false)
                    }
                    if model.undo != nil {
                        Button("撤销回原文") { model.action("undo") }
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(height: 24)

                if model.phase == .fallback {
                    Button("去 Friend Voice 开启") { model.action("open") }
                        .font(.subheadline).buttonStyle(.borderedProminent)
                        .frame(maxHeight: .infinity)
                } else {
                    Ribbon(phase: model.phase, levels: model.levels, visible: model.visible)
                        .allowsHitTesting(false)
                }

                HStack(spacing: 0) {
                    key("cancel", "xmark", "取消", enabled: live)
                    key("done", "checkmark", "完成", enabled: live)
                        .foregroundStyle(live ? Color.accentColor : Color.primary)
                    key("globe", "globe", "切换键盘", enabled: model.globe)
                    key("delete", "delete.left", "退格").buttonRepeatBehavior(.enabled)
                    key("return", "arrow.up.circle", "发送或换行")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .background(.ultraThinMaterial, in: shape)
        .background((dark ? Color.black : Color.white).opacity(0.8), in: shape)
        .overlay(shape.strokeBorder(.white.opacity(dark ? 0.14 : 0.8), lineWidth: 0.7)
            .allowsHitTesting(false))
        .shadow(color: .black.opacity(dark ? 0.22 : 0.09), radius: 4, y: 2)
        .padding(.horizontal, 11).padding(.vertical, 7)
    }

    private func key(_ action: String, _ symbol: String, _ label: String, enabled: Bool = true) -> some View {
        Button { model.action(action) } label: {
            Image(systemName: symbol)
                .font(.system(size: action == "return" ? 25 : 20, weight: .light))
                .frame(minWidth: 36, maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(label))
        .disabled(!enabled).opacity(enabled ? 1 : 0.28)
    }
}

private struct Ribbon: View {
    let phase: Panel.Phase
    let levels: [Double]
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let live = phase == .live
        let busy = phase == .busy
        let paused = !visible || reduceMotion || !(live || busy || phase == .idle)
        let recent = levels.suffix(4)
        let volume = min(1, recent.reduce(0, +) * 2.5)
        let amplitude = live ? 0.18 + volume * 0.68 : (busy ? 0.48 : 0.24)
        let speed = busy ? 4.8 : (live ? 2.6 : 0.85)
        let colors = scheme == .dark
            ? [Color(red: 0.48, green: 0.92, blue: 1), Color(red: 0.82, green: 0.7, blue: 1)]
            : [Color(red: 0.22, green: 0.73, blue: 0.98), Color(red: 0.68, green: 0.52, blue: 1)]

        TimelineView(.animation(minimumInterval: live ? 1.0 / 60 : 1.0 / 30, paused: paused)) { tick in
            Canvas { context, size in
                let time = paused ? 0 : tick.date.timeIntervalSinceReferenceDate * speed
                let ink = GraphicsContext.Shading.linearGradient(Gradient(colors: colors),
                    startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0))
                let mid = Double(size.height) / 2
                for layer in 0..<3 {
                    var path = Path()
                    let offset = Double(layer) * 1.15
                    for i in 0...96 {
                        let u = Double(i) / 96
                        let angle = u * Double.pi
                        let wave = sin(angle * 4 - time + offset)
                        let ripple = sin(angle * 7 + time * 0.6 - offset)
                        let y = mid + mid * amplitude * sin(angle) * (0.75 * wave + 0.25 * ripple)
                        let point = CGPoint(x: Double(size.width) * u, y: y)
                        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                    context.opacity = 0.12
                    context.stroke(path, with: ink, lineWidth: 5)
                    context.opacity = 0.95 - Double(layer) * 0.23
                    context.stroke(path, with: ink, lineWidth: 1.5)
                }
            }
        }
    }
}
