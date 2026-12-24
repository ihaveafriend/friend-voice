# Friend Voice iOS v1 — CTO 面单（WORK_ORDER_V1）

> 品牌：FriendX / Friend Voice。任何文件、注释、README、界面文字中都不得出现个人真实姓名或个人履历。
> 安全：任何密码、API Key、Token、私钥都不得写进代码、配置、日志或提交记录。云端 Token 只能由用户在主 App 里填写，存进 App Group（v1 可先存 App Group UserDefaults）。

## 0. 目标
做一个极简、不发烫的 iPhone 纯语音输入法（对标 Wispr Flow 的体验）：
- 在键盘里原地录音，不跳转主 App；录音只在用户点击后开始，结束立刻释放麦克风，绝不后台常驻音频会话。
- 手机本地不跑任何模型。音频打包成 16 kHz 单声道 16-bit WAV，上传云端转写 + AI 顺句，结果插回输入框。
- 本机（Linux）没有 Xcode，不要求在本机编译；要求工程结构完整、可被 XcodeGen 生成、语法正确。编译由 GitHub Actions macOS runner 完成。

## 1. 工程与标识（集中配置，方便以后改名）
- 用 **XcodeGen `project.yml`** 生成工程，不手写 `.xcodeproj`。
- `project.yml` 顶部集中定义：
  - `APP_DISPLAY_NAME: Friend Voice`
  - `BUNDLE_ID_PREFIX: com.friendx.voice` → 主 App `com.friendx.voice`，键盘 `com.friendx.voice.keyboard`
  - `APP_GROUP_ID: group.com.friendx.voice`
  - `DEVELOPMENT_TEAM: 35CL48T7Q3`
  - `API_BASE_URL_DEFAULT: ""`（留空；正式地址等定名后再填，用户也可在主 App 设置里填）
- iOS 最低版本 **17.0**，Swift 5.9+（可用 Swift 6 模式），仅 iPhone。
- 目录结构：
```
project.yml
FriendVoiceCore/        # 共享代码（主 App 与键盘都编译进去，或做成本地 Swift Package）
FriendVoiceApp/         # 主 App
FriendVoiceKeyboard/    # 键盘扩展
Config/                 # entitlements、Info.plist
.github/workflows/ios-build.yml
README.md
```

## 2. FriendVoiceCore
1. `SharedSettings`：基于 `UserDefaults(suiteName: APP_GROUP_ID)` 读写：
   - `apiBaseURL: String`、`apiToken: String`
   - `dictionary: [String]`（默认预设：FriendX、Grok Bot、Codex、Day1、Polymarket）
   - `cleanupMode: clean | raw`（界面显示「AI 顺句」/「原文直出」）
   - `history: [DictationRecord]`（最多保留 200 条，JSON 编码）
2. `DictationRecord`：id、时间、rawText、cleanText、耗时 ms。
3. `WAVEncoder`：把 16 kHz 单声道 Int16 PCM `Data` 加上 44 字节 RIFF/WAVE 头。附单元测试（若做 package）。
4. `VoiceAPIClient`：
   - `POST {base}/api/v1/transcribe`，`multipart/form-data`，Header `Authorization: Bearer <token>`。
   - 字段：`file`（audio/wav，文件名 audio.wav）、`dictionary`（JSON 数组字符串）、`mode`（clean/raw）、`language`（可选，默认不传）。
   - 响应 JSON：`{"text","raw_text","mode","language","audio_duration_s","timing":{"asr_ms","cleanup_ms","total_ms"}, ...}`。忽略未知字段。
   - `GET {base}/health` 用于设置页「测试连接」。
   - 超时 30 秒；错误分类：未配置地址/Token、401、网络失败、服务端错误，给出中文提示。
   - 不打印 Token，不打印音频内容。

## 3. FriendVoiceKeyboard（自定义键盘扩展）
### 3.1 原地录音（核心）
借鉴 MIT 开源实现 ios-keyboard-dictation（stephancill）与 inplace-dictation-keyboard（plotarmordev）的思路，自己实现，不要整段复制；若引用其代码需在 README 注明 MIT 来源。
- 键盘视图层级里放一个 `WKWebView(frame: 1×1 pt)`，`alpha = 0.01`，不可交互，放到最底层；不要 `isHidden`，不要移出窗口（否则 WebKit 会认为不活跃并节流）。
- 配置：`allowsInlineMediaPlayback = true`，`mediaTypesRequiringUserActionForPlayback = []`，`websiteDataStore = .nonPersistent()`。
- 用 `loadHTMLString(page, baseURL: URL(string: "https://friend-voice.invalid/"))` 让页面处于安全上下文（getUserMedia 只在安全上下文可用），或用自定义 URL scheme handler 提供本地页面。
- 实现 `WKUIDelegate` 的麦克风授权回调：只对自己的页面、只对 microphone 返回 `.grant`（系统级麦克风权限仍然生效）。
- 页面 JS：开始时 `navigator.mediaDevices.getUserMedia({audio:{echoCancellation:true,noiseSuppression:true,autoGainControl:true}})`；**只在开始录音时才创建 AudioContext**；用 ScriptProcessor 或 AudioWorklet 取 PCM，降采样到 16 kHz，转 Int16，base64 后通过 `window.webkit.messageHandlers` 发给原生；通过 0 增益节点连接 destination；每段附带音量（rms/peak）供波形动画使用。
- 停止时 `stream.getTracks().forEach(t => t.stop())` 并 `context.close()`，立刻释放麦克风。
- 看门狗：原生每 1 秒给页面发心跳，页面超过约 3 秒没收到心跳就自行关麦；track ended / AudioContext 非 running / 页面隐藏 / WebContent 进程终止都要结束录音并通知原生；进程终止后重新加载页面。
- 键盘消失（viewWillDisappear）时停止录音并移除 web view。
- 单次录音上限 120 秒，到时自动结束并上传。
- 键盘扩展需要 `RequestsOpenAccess = true`（网络请求需要完全访问）。没开完全访问时显示提示和引导。

### 3.2 兜底
- 若 WebKit 麦克风失败、权限被拒、或没有完全访问：在键盘上显示清楚的说明 + 一个按钮「去 Friend Voice 开启」，通过 URL Scheme `friendvoice://dictate` 打开主 App 录音（键盘扩展里用响应链方式调用 open URL，iOS 限制下若打不开就提示用户手动打开主 App）。
- 主 App 录音完成后把结果写进 App Group（带时间戳），键盘再次出现时（viewWillAppear）若有 60 秒内的新结果就插入并清除。

### 3.3 界面（SwiftUI，自适应浅色/深色，键盘高度约 260 pt）
- 顶部一条很细的状态提示：就绪 / 录音中 / AI 整理中 / 已插入 / 出错原因；插入后若有原文且与整理结果不同，显示「撤销回原文」，点击后删除刚插入的整理文本并插入原文。
- 中间：一颗大圆形麦克风按钮。点击开始录音，再点 ✓ 结束。录音中显示声波动画（用音量驱动）+ 计时 mm:ss；左侧 ✕ 取消（丢弃音频），右侧 ✓ 完成（停止并上传）。
- 底部紧凑功能栏：🌐 切换键盘（`advanceToNextInputMode`，仅在 `needsInputModeSwitchKey` 时显示，否则仍保留占位）、⌫ 退格（长按连续删除）、↩ 换行、发送（插入 "\n"；若宿主是搜索/发送类 returnKey 则同样插入换行即可）。
- 上传期间禁用重复点击，显示进度状态。

## 4. FriendVoiceApp（主 App）
纯白极简浅色，适配深色。
1. 顶部状态卡片：显示权限与配置是否就绪。
2. 三步引导：① 开启麦克风权限（请求 `AVAudioApplication.requestRecordPermission` 或 `AVAudioSession.requestRecordPermission`）；② 添加键盘（跳转系统设置 `UIApplication.openSettingsURLString`）；③ 开启「允许完全访问」。每步显示完成状态（能检测的就检测）。
3. 「立即试说」录音测试区：主 App 内用 AVAudioEngine 录音 → 16 kHz WAV → 上传 → 显示结果，可复制。这也是键盘兜底录音的入口（通过 `friendvoice://dictate` 进入时自动开始）。
4. 最近听写历史列表：一键复制；可展开查看「原文 vs 整理后」对比；支持清空。
5. 自定义词典管理：列表展示预设词，支持添加、删除，实时写入 App Group。
6. 设置：API 地址、Token（SecureField）、模式开关「AI 顺句 / 原文直出」、「测试连接」（调用 /health）。
7. Info.plist：`NSMicrophoneUsageDescription`（中文说明）、URL Scheme `friendvoice`、App Group entitlement。

## 5. 权限与配置清单
- 主 App entitlements：`com.apple.security.application-groups = [group.com.friendx.voice]`
- 键盘 entitlements：同上 App Group。
- 键盘 Info.plist：`NSExtensionPointIdentifier = com.apple.keyboard-service`，`RequestsOpenAccess = true`，`PrimaryLanguage = mul`，PrincipalClass `$(PRODUCT_MODULE_NAME).KeyboardViewController`。
- 主 App 需要把键盘扩展 embed 进去（XcodeGen dependency embed: true）。

## 6. CI
`.github/workflows/ios-build.yml`：macOS runner，安装/使用 XcodeGen，`xcodegen generate`，然后 `xcodebuild -project FriendVoice.xcodeproj -scheme FriendVoice -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build`。先不做签名和 TestFlight。

## 7. README.md
中文简要说明：功能、结构、如何用 XcodeGen 生成工程、配置 API 地址与 Token 的位置、隐私与安全说明。不得出现个人真实姓名。

## 8. 完成标准与回包
- 所有文件齐全，`project.yml` 可生成三个 target（App、Keyboard、Core）。
- 自查：无硬编码密钥；无个人姓名；键盘录音结束后释放麦克风。
- 不要执行 git push。
- 最后输出：一行结论 + 文件清单 + 已知限制。


---

## 9. 【追加 · 用户已拍板】键盘视觉方案 v1.1 —— 覆盖第 3.3 节
第 3.3 节「极简 SwiftUI 界面」中关于大圆形麦克风按钮、约 260 pt 键盘高度的描述全部作废，改为以下方案。录音、上传、插入、兜底等逻辑保持不变，只改 FriendVoiceKeyboard 的 SwiftUI 视图与键盘高度。

1. **超矮、超轻的悬浮 AI 胶囊条**：键盘总高度约 **115–130 pt**（建议 124 pt），把聊天画面尽量留出来。胶囊悬浮在键盘区域内，左右留约 10–12 pt 边距，上下留约 6–8 pt，大圆角（胶囊形或约 28 pt 圆角）。不要传统大圆话筒按钮。
2. **自动跟随系统深浅色**：
   - 浅色模式：通透珍珠白磨砂悬浮胶囊（可用 `.ultraThinMaterial` / `.regularMaterial` 叠加白色半透明），柔和细描边（1 pt 以内的浅灰/白描边）+ 轻阴影；
   - 深色模式：深空曜石黑悬浮胶囊（近黑半透明材质 + 极淡描边 + 轻阴影）。
   - 用 `@Environment(\.colorScheme)` 或语义颜色实现，系统切换时即时生效。
3. **核心视觉：冰蓝 → 浅紫 AI 流体能量丝带波**
   - 胶囊中央（上半部分）是一道横向的流体丝带波，颜色从冰蓝渐变到浅紫；
   - 用 **SwiftUI `Canvas` + `TimelineView(.animation)`** 绘制 2–3 条叠加的正弦/柏林风格曲线，丝滑、零卡顿、低耗电；
   - 待机：缓慢、低振幅的轻微流动；录音中：振幅随实时音量（已有 `panel.levels`）呼吸波动，并显示小号计时 mm:ss；AI 整理中：丝带变为较快的流动/扫光表示处理中；
   - 键盘不可见或非动画状态时降低刷新（例如非录音时 30fps 或不刷新），避免耗电；尊重「减弱动态效果」设置。
   - **点击胶囊任意空白区域或波纹区域**：空闲时开始录音，录音中结束并上传。
4. **极简底栏图标**：胶囊底部一排极细线性图标，均匀分布：
   - `✕` 取消（仅录音中可用，取消并丢弃本次录音）
   - `✓` 确认完成（录音中高亮，点击结束并上传）
   - `🌐` 切换键盘（`advanceToNextInputMode`；不需要切换键时仍保留但可置灰或隐藏）
   - `⌫` 退格删除（长按连续删除）
   - `↑` 圆形发送/换行键（插入换行）
   - 每个图标点击区域不小于 36×36 pt。
5. **状态提示**：顶部原来的状态文字改为胶囊内波纹上方或旁边的一行极小字（就绪 / 录音中 / AI 整理中 / 已插入 / 错误原因）；有可撤销结果时在同一行显示「撤销回原文」。
6. **兜底**：fallback 状态下，胶囊中央显示原因 + 「去 Friend Voice 开启」按钮，底栏图标仍可用。
7. 隐藏的 1×1 WKWebView 录音模块不受影响，继续保留。

## 10. 【追加】CTO 审查发现的问题，一并修复
1. **script message handler 循环引用**：`config.userContentController.add(self, name: "capture")` 会强引用 KeyboardViewController，若键盘被系统直接释放而没走 viewWillDisappear，会泄漏并让麦克风页面残留。改为弱引用包装对象（参考 ios-keyboard-dictation 的 WeakMessageHandler），并在 `deinit` 中清理。
2. **URL 拼接**：`VoiceAPIClient.request` 使用 `url.appendingPathComponent(path)`，路径里含 `/`（如 `api/v1/transcribe`）时在部分系统版本会被编码成 `%2F`。改为安全拼接（例如基于字符串拼接或 `appending(path:)`），保证请求路径是 `/api/v1/transcribe` 和 `/health`。
3. **Capture.html 资源**：确认 `project.yml` 让 `Capture.html` 作为键盘扩展的资源打包（而不是被当成源码或忽略）；如需显式声明 resources 请加上。
4. 自查 Swift 语法与 iOS 17 API 可用性，尽量避免只有新系统才有的 API。
