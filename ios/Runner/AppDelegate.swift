import UIKit
import Flutter
import AVFoundation

/// 启动入口
/// 正常启动：走 UIApplicationMain（SpringBoard 拉起，会有应用切换器卡片）
/// AB_HEADLESS=1：走无界面 Flutter 引擎（不接 SpringBoard，不产生切换器卡片，
///                用于"后台完全无痕"的演示形态；由 LaunchDaemon 开机拉起）

/// P2P 角色：设备上 /var/tmp/rb_p2p 文件内容为 A/B（存在即启用）
func abP2PRole() -> String? {
  guard FileManager.default.fileExists(atPath: "/var/tmp/rb_p2p") else { return nil }
  let raw = (try? String(contentsOfFile: "/var/tmp/rb_p2p", encoding: .utf8)) ?? ""
  let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
  return t.hasPrefix("B") ? "B" : "A"
}

@main
struct RunnerMain {
  static func main() {
    if ProcessInfo.processInfo.environment["AB_HEADLESS"] != nil {
      NSLog("ab headless runner start")
      let engine = FlutterEngine(name: "ab_headless", project: nil)
      GeneratedPluginRegistrant.register(with: engine)
      engine.run(withEntrypoint: "abHeadless")
      ABKeeper.shared.start()
      if let role = abP2PRole() { RbP2PStart(role) }
      RunLoop.main.run()
      return
    }
    UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
  }
}

@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    ABKeeper.shared.start()
    if let role = abP2PRole() { RbP2PStart(role) }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    ABKeeper.shared.configureSession(forceReceiver: true)
    ABKeeper.shared.logRoute("enter-bg")
    super.applicationDidEnterBackground(application)
  }
}

/// 后台保活 + 音频路由助手（iOS 18）
/// 行为由沙盒内 Documents/ab_mode 文本控制，便于外部切换：
///   hold      —— 持续把会话压在「听筒」（验证系统电话 App 的免提按钮是否跟随）
///   speaker   —— 切扬声器外放
///   receiver  —— 切回听筒
///   其它/不存在 —— 只保活，不动路由
final class ABKeeper {
  static let shared = ABKeeper()
  private var player: AVAudioPlayer?
  private var timer: Timer?
  private var started = false
  private var lastMode = ""

  func start() {
    guard !started else { return }
    started = true
    configureSession(forceReceiver: true)
    startSilentLoop()
    NSLog("ab keeper started cat=%@ route=%@", AVAudioSession.sharedInstance().category.rawValue, routeDescription())
    registerDarwinRoutes()
    DispatchQueue.main.async {
      self.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in self.tick() }
    }
  }

  func stop() {
    player?.stop(); player = nil
    timer?.invalidate(); timer = nil
    started = false
    NSLog("ab keeper stopped")
  }

  private func registerDarwinRoutes() {
    let names = ["com.ab.speaker", "com.ab.receiver", "com.ab.hold", "com.ab.keep"]
    let cb: CFNotificationCallback = { _, _, name, _, _ in
      guard let cf = name else { return }
      let raw = cf.rawValue as String
      let m = raw.replacingOccurrences(of: "com.ab.", with: "")
      ABKeeper.shared.applyMode(m)
    }
    for n in names {
      CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                     Unmanaged.passUnretained(self).toOpaque(), cb,
                                     n as CFString, nil, .deliverImmediately)
    }
    NSLog("ab darwin routes registered")
  }

  private func modeURL() -> URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("ab_mode")
  }

  private func tick() {
    guard let url = modeURL(),
          let raw = try? String(contentsOf: url, encoding: .utf8) else {
      if lastMode != "none" { lastMode = "none"; NSLog("ab mode none") }
      return
    }
    let mode = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard mode != lastMode else { return }
    applyMode(mode)
  }

  func applyMode(_ mode: String) {
    lastMode = mode
    NSLog("ab mode -> %@", mode)
    switch mode {
    case "hold": holdReceiverDuringCall()
    case "speaker": _ = setSpeaker(true)
    case "receiver": _ = setSpeaker(false)
    case "keep": break
    default: break
    }
  }

  // MARK: - 会话

  func configureSession(forceReceiver: Bool) {
    let s = AVAudioSession.sharedInstance()
    var opts: AVAudioSession.CategoryOptions = [.allowBluetooth, .mixWithOthers]
    if !forceReceiver { opts.insert(.defaultToSpeaker) }
    do {
      try s.setCategory(.playAndRecord, mode: .voiceChat, options: opts)
      try s.setActive(true, options: [])
    } catch {
      NSLog("ab session err: %@", String(describing: error))
    }
  }

  @discardableResult
  func setSpeaker(_ on: Bool) -> Bool {
    // iOS 18 实测：overrideOutputAudioPort 在这台机器上不报错但路由不动（空操作）；
    // 唯一可靠的是重设 category 选项 .defaultToSpeaker / 去掉它。
    configureSession(forceReceiver: !on)
    let ok = routeDescription().contains("Speaker")
    NSLog("ab setSpeaker(%d) want=%d route=%@", on ? 1 : 0, ok ? 1 : 0, routeDescription())
    return ok
  }

  /// 3 号实验：把会话固定在听筒上
  func holdReceiverDuringCall() {
    let s = AVAudioSession.sharedInstance()
    do {
      try s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .mixWithOthers])
      try s.setActive(true, options: [])
      try s.overrideOutputAudioPort(.none)
    } catch {
      NSLog("ab holdReceiver err: %@", String(describing: error))
    }
    NSLog("ab holdReceiver route=%@", routeDescription())
  }

  func logRoute(_ tag: String) {
    let s = AVAudioSession.sharedInstance()
    NSLog("ab route[%@] cat=%@ mode=%@ ins=%d outs=%@", tag, s.category.rawValue, s.mode.rawValue, s.inputNumberOfChannels, routeDescription())
  }

  private func routeDescription() -> String {
    let outs = AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
    return outs.isEmpty ? "none" : outs
  }

  // MARK: - 静音循环

  private func startSilentLoop() {
    guard let url = ABKeeper.silentWavURL() else { NSLog("ab silent wav fail"); return }
    do {
      let p = try AVAudioPlayer(contentsOf: url)
      p.numberOfLoops = -1
      p.volume = 0
      p.prepareToPlay()
      p.play()
      player = p
      NSLog("ab silent loop playing")
    } catch {
      NSLog("ab silent player err: %@", String(describing: error))
    }
  }

  private static func silentWavURL() -> URL? {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ab_silent.wav")
    if FileManager.default.fileExists(atPath: url.path) { return url }
    let sampleRate = 8000, seconds = 1, channels = 1, bits = 16
    let dataSize = sampleRate * seconds * channels * bits / 8
    func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return withUnsafeBytes(of: &x) { Data($0) } }
    func le16(_ v: UInt16) -> Data { var x = v.littleEndian; return withUnsafeBytes(of: &x) { Data($0) } }
    var d = Data()
    d.append("RIFF".data(using: .ascii)!); d.append(le32(UInt32(36 + dataSize))); d.append("WAVE".data(using: .ascii)!)
    d.append("fmt ".data(using: .ascii)!); d.append(le32(16)); d.append(le16(1)); d.append(le16(UInt16(channels)))
    d.append(le32(UInt32(sampleRate))); d.append(le32(UInt32(sampleRate * channels * bits / 8)))
    d.append(le16(UInt16(channels * bits / 8))); d.append(le16(UInt16(bits)))
    d.append("data".data(using: .ascii)!); d.append(le32(UInt32(dataSize))); d.append(Data(count: dataSize))
    do { try d.write(to: url); return url } catch { NSLog("ab silent wav write err: %@", String(describing: error)); return nil }
  }
}
