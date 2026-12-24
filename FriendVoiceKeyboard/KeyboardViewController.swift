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
    @Published var levels = Array(repeating: 0.0, count: 19)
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
        view.backgroundColor = .systemBackground
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        let height = view.heightAnchor.constraint(equalToConstant: 260)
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
    /// Dark: pure black. Light: pure white.
    static func fvBackground(_ dark: Bool) -> Color { dark ? .black : .white }
    /// Dark: #1C1C1E. Light: #F2F2F7.
    static func fvKey(_ dark: Bool) -> Color {
        dark ? Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255)
             : Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF7 / 255)
    }
}

private struct KeyboardPanel: View {
    @ObservedObject var model: Panel
    @Environment(\.colorScheme) private var scheme
    private var live: Bool { model.phase == .live }
    private var dark: Bool { scheme == .dark }
    /// Main round button: white in dark mode, black in light mode.
    private var ink: Color { dark ? .white : .black }
    private var onInk: Color { dark ? .black : .white }

    private var hint: String {
        switch model.phase {
        case .loading: return "正在准备…"
        case .idle: return model.status == "就绪" || model.status == "正在准备" ? "点击说话" : model.status
        case .starting: return "正在开启麦克风…"
        case .live: return "正在听，点击结束"
        case .busy: return "转写中…"
        case .fallback: return model.status
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            // Minimal timer while listening (e.g. 0:04); keeps layout stable otherwise.
            Text(live ? String(format: "%d:%02d", model.seconds / 60, model.seconds % 60) : " ")
                .font(.system(size: 15, weight: .regular)).monospacedDigit()
                .foregroundStyle(Color(uiColor: .secondaryLabel))
                .frame(height: 20)

            if model.phase == .fallback {
                Button { model.action("open") } label: {
                    Text("去 Friend Voice 开启麦克风")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(onInk)
                        .padding(.horizontal, 24)
                        .frame(height: 52)
                        .background(ink, in: Capsule())
                }
                .padding(.top, 14)
            } else {
                mainButton.padding(.top, 14)
            }

            Text(model.phase == .fallback ? " " : hint)
                .font(.system(size: 14))
                .foregroundStyle(Color(uiColor: .secondaryLabel))
                .lineLimit(1).minimumScaleFactor(0.8)
                .padding(.top, 14)
                .allowsHitTesting(false)

            Spacer(minLength: 0)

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
                        .background(Color.fvKey(dark), in: Capsule())
                        .contentShape(Capsule())
                }
                .accessibilityLabel(Text("发送或换行"))
            }
            .frame(height: 40)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.fvBackground(dark))
    }

    private var mainButton: some View {
        let enabled = live || model.phase == .idle
        let busy = model.phase == .busy || model.phase == .loading || model.phase == .starting
        return Button {
            model.action(live ? "done" : "record")
        } label: {
            ZStack {
                Circle().fill(ink)
                if busy {
                    ProgressView().controlSize(.regular).tint(onInk)
                } else if live {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(onInk)
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(onInk)
                }
            }
            .frame(width: 76, height: 76)
            .frame(width: 112, height: 104) // generous tap area
            .contentShape(Rectangle())
            .opacity(enabled || busy ? 1 : 0.6)
        }
        .disabled(!enabled)
        .accessibilityLabel(Text(live ? "结束录音" : "点击说话"))
    }

    private func bottomKey(_ action: String, _ symbol: String, _ label: String) -> some View {
        Button { model.action(action) } label: {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(Color.primary)
                .frame(width: 54, height: 40)
                .background(Color.fvKey(dark), in: Capsule())
                .contentShape(Capsule())
        }
        .accessibilityLabel(Text(label))
    }
}
