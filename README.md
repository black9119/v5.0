# ios_voice_controller v5.0

iOS 仿系统电话（Flutter）。UI 与基础业务代码沿用 4.0（4.0.38），**A 端音频采集/播放改为自建 VPIO 全双工链路**。

## v5.0 架构（相对 4.0 的变更）

### A 端（iPhone 7 / iOS 12）：自建 VPIO + ZEGO 自定义音频 IO
- `plugins/rb_voice/ios/Classes/RbVpioEngine.{h,m}`：直接用 AudioUnit API 创建
  `kAudioUnitSubType_VoiceProcessingIO`（iOS 7+，iOS 12 可用；不走 iOS 13+ 才开放的
  `AVAudioEngine.setVoiceProcessingEnabled`），单 IO 全双工：
  - input bus(1) → 系统 AEC/NS/AGC 处理后的 48k float PCM → 转 int16 →
    `sendCustomAudioCapturePCMData:dataLength:param:` 上行给 ZEGO；
  - `fetchCustomAudioRenderPCMData:dataLength:param:` 拉 ZEGO 远端（B 端变声）PCM →
    填 VPIO output bus(0)，按播放增益放大 + 软限幅输出；这份播放 PCM 同时是 VPIO AEC 的参考信号。
- `RbVoicePlugin.m`：新增 `vpioStart / vpioStop / vpioSetGain / vpioInfo` 四个方法；
  `setSpeaker` 同步切换 VPIO 的扬声器路由；会话看门狗继续维持 PlayAndRecord/VoiceChat。
- `lib/zego_service.dart`：
  - A 端 `loginRoom` 时 `enableCustomAudioIO(true, ZegoCustomAudioConfig(ZegoAudioSourceType.Custom))`；
  - A 端 `startPublish` 一律先起 VPIO（`_startVpioCapture`），失败回退 4.0 的 Zego 自带麦克风；
  - 免提时 VPIO 播放增益 1.5、听筒 1.0；挂断时 `vpioStop`。
- 系统 VPIO 的 AEC 参考信号与本机播放流同源同域，免提大声播放时回声被硬件/DSP 级消除，
  A 端上行只含人声 → 不再出现免提啸叫；AGC 由系统控制，不放大环境音。

### B 端（iPhone XR / iOS 18）：沿用 4.0
- Zego 自带麦克风 + `onProcessCapturedAudioData` inline MeanVC2 流式变声，未改动。

## 构建
- `.github/workflows/build-ios.yml`（Manual Build Unsigned IPA iOS12）：GitHub Actions 手动触发，产出无签名 IPA。
- App 版本：`pubspec.yaml` `version: 5.0.19+20`，`lib/main.dart` `kBuildTag = 'v500+1'`。
