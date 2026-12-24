# Friend Voice

FriendX 的 iPhone 语音键盘，支持 iOS 17 及以上。点击麦克风开始，点勾结束并上传，点叉丢弃。每次最多 120 秒。支持 AI 顺句、原文直出、自定义词典和最近 200 条历史。

## 工程

- FriendVoiceCore 静态库负责共享设置、WAV 封装和网络请求。
- FriendVoiceKeyboard 扩展使用本地 WebKit 页面采集语音，SwiftUI 显示状态和音量。
- FriendVoiceApp 提供引导、AVAudioEngine 试说、历史和设置。
- Config 保存两个产品的权限与属性清单。标识、团队和服务默认值集中在 project.yml。

在安装 Xcode 15 或更新版本的 Mac 上从仓库根目录运行以下命令。

```sh
brew install xcodegen
xcodegen generate
open FriendVoice.xcodeproj
```

选择 FriendVoice scheme。真机调试需为两个产品配置签名并注册相同的 App Group。GitHub Actions 仅做模拟器无签名构建。

## 使用与隐私

1. 在主 App 授权麦克风，在「设置」填写 HTTPS 服务根地址和 Token。测试连接调用 GET /health，仅验证服务可达。切换服务前请先清空旧 Token。
2. 在系统设置 → 通用 → 键盘 → 键盘添加 Friend Voice 并允许完全访问。切换到键盘后，主 App 会记录曾成功访问，无法实时确认权限撤销。
3. 录音结束后向配置的服务 POST /api/v1/transcribe，提交 16 kHz 单声道 16 位 WAV、词典和模式。设备不运行模型，不保存录音文件，不记录音频或凭据日志。服务端数据保留规则由服务提供方决定。
4. 键盘内麦克风和打开主 App 均受系统限制。点击「去 Friend Voice 开启」会尝试调用 friendvoice://dictate 自动开始录音。其他应用也能请求打开此链接，请留意系统打开提示。若无法跳转，手动打开主 App 试说，点「交给键盘插入」。在 60 秒内回到目标输入框唤起键盘，下一次出现的键盘会消费结果。完全访问关闭时请复制粘贴。
5. Token、词典、历史和待插入文本使用 App Group UserDefaults 共享，未使用钥匙串。请仅使用可信服务。历史可在主 App 清空。宿主限制可读上下文时，撤销可能不可用。

## 真机验收

检查首次授权、拒绝权限、断网、401、取消、切换键盘、返回后台及 120 秒自动提交。通过系统麦克风指示确认录音结束后释放。分别验证原文撤销、跨应用回填和超时后不插入。模拟器构建不能验证这些系统行为。
