import 'dart:async';

import 'package:flutter/services.dart';

/// 原生变声桥接。
///
/// 三个方法：
///   - [enable]   开麦 + 起 WSOLA 变声（pitch 为半音，>0 抬高变女声）
///   - [setPitch] 通话中实时改音调
///   - [stop]     关麦、释放引擎、销毁 DSP 上下文
///
/// 处理完的 PCM 通过 [onPcm] 回调吐出（16bit 小端、单声道、48kHz，
/// 与 Zego `sendCustomAudioCapturePCMData` 要求的格式一致）。
class RbVoice {
  RbVoice._();
  static final RbVoice instance = RbVoice._();

  static const MethodChannel _channel = MethodChannel('rb_voice');

  void Function(Uint8List data)? onPcm;

  /// v5.0.5：原生侧运行期掉线（ONNX 报错自愈失败、通话中热切音色失败）时回调。
  /// 参数是给用户看的中文原因，B 端通话页据此出红字。
  /// 之前这些失败只写进 voice.log，界面一声不响 —— 真机那通 12 分钟里
  /// 后 8.6 分钟已经完全没变声，用户是靠"听着不对"猜出来的。
  void Function(String reason)? onVoiceFallback;

  /// v5.0.20：第三方通话事件（运营商来电/接通/挂断、音频会话被中断/恢复）。
  /// kind 取值：carrierIncoming / carrierAnswered / carrierOutgoing / carrierEnded /
  /// sessionInterrupted / sessionResumed。我们不是 CallKit 通话，系统不会给我们发
  /// "被保持"，只会直接掐掉会话，所以来电必须自己判、自己收尾。
  void Function(Map<String, dynamic> ev)? onCallEvent;

  bool _hooked = false;
  Future<bool>? _warming;

  /// 打一行日志到原生侧，同时落盘到沙盒 Documents/rvc/voice.log（沿用旧日志目录）。
  /// 闪退后可事后拉文件查证，不依赖实时 syslog。
  void logf(String msg) {
    _channel.invokeMethod<void>('log', msg).catchError((Object _) => null);
  }

  /// 打内存占用（判断是否被系统 jetsam 杀掉）
  /// 打一份音频会话现场：category/mode/采样率/输出音量/当前路由。
  /// 「对方没声音」到底是没拉到流还是播放被掐，这条一出来就能定性。
  void logSession(String tag) {
    _channel.invokeMethod<void>('logSession', tag).catchError((Object _) => null);
  }

  void logFootprint(String tag) {
    _channel.invokeMethod<void>('logFootprint', tag).catchError((Object _) => null);
  }

  /// 预热：提前把音色模型编译+装载好。选音色时或进通话页时调用一次，
  /// 这样接听那一刻直接开采集出声，不需要现场编译 230MB 的模型。
  Future<bool> preload(String voice) {
    // voice 为空表示"原声"：仍下发到原生侧，让 switchVoice('') 释放已装载的
    // MeanVC2 会话；之前这里直接 return，原生会继续留着上一个音色的 103MB 模型。
    final Future<bool> f = _channel
        .invokeMethod<int>('preload', <String, dynamic>{'voice': voice})
        .then<bool>((int? v) => v == 1, onError: (Object _) => false);
    _warming = f;
    return f;
  }

  /// v5.0：启动自建 VPIO（VoiceProcessingIO）全双工引擎。
  /// 采集 PCM 由原生直接 sendCustomAudioCapturePCMData 送 ZEGO 上行，
  /// 远端音频由原生 fetchCustomAudioRenderPCMData 填进 VPIO 输出总线。
  Future<bool> vpioStart({double playGain = 1.0, bool agc = true}) async {
    final int r = await _channel.invokeMethod<int>('vpioStart', <String, dynamic>{
      'playGain': playGain,
      'agc': agc,
    }).then<int>((int? v) => v ?? 0, onError: (Object _) => 0);
    return r == 1;
  }

  Future<void> vpioStop() {
    return _channel.invokeMethod<void>('vpioStop').catchError((Object _) => null);
  }

  Future<void> vpioSetGain(double playGain) {
    return _channel
        .invokeMethod<void>('vpioSetGain', <String, dynamic>{'playGain': playGain})
        .catchError((Object _) => null);
  }

  Future<bool> vpioInfo() async {
    try {
      final Map<dynamic, dynamic>? m =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('vpioInfo');
      return m != null && m['running'] == true;
    } catch (_) {
      return false;
    }
  }

  /// v5.0.15 诊断版：切换 VPIO 真机对照档位（1~7），返回实际生效档位。
  /// 1 基线 / 2 关渐变 / 3 关限幅 / 4 IO20ms / 5 旁路语音处理 / 6 断流重复帧 / 7 关AGC
  Future<int> vpioDiag(int profile) async {
    try {
      final int? r = await _channel
          .invokeMethod<int>('vpioDiag', <String, dynamic>{'profile': profile});
      return r ?? 1;
    } catch (_) {
      return 1;
    }
  }

  Future<void> _hook() async {
    if (_hooked) return;
    _hooked = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'pcm') {
        final Uint8List? data = _asBytes(call.arguments);
        if (data != null) onPcm?.call(data);
      } else if (call.method == 'voiceFallback') {
        final Object? arg = call.arguments;
        if (arg is String && arg.isNotEmpty) onVoiceFallback?.call(arg);
      } else if (call.method == 'callEvent') {
        final Object? arg = call.arguments;
        if (arg is Map) {
          onCallEvent?.call(Map<String, dynamic>.from(arg));
        }
      }
      return null;
    });
  }

  Uint8List? _asBytes(dynamic arg) {
    if (arg is Uint8List) return arg;
    if (arg is List) return Uint8List.fromList(arg.cast<int>());
    return null;
  }

  /// 预热麦克风引擎（含系统 VPIO）。
  ///
  /// VPIO 初始化会走 AVFCapture 的全局设备锁，如果和 Zego 首次枚举设备同时发生
  /// 就会死锁（接听瞬间闪退）。所以进通话页、选音色时先起好，接听只做轻量校正。
  /// 返回采集采样率，0 表示没起来。
  ///
  /// [pitch] 预热时就把当前预设的半音带上：shifter 是按这个值创建并做变调的，
  /// 预热不传就会用插件默认的 8.0，之后 enable 传别的值也改不动已经在跑的那个。
  Future<int> prewarm({
    double pitch = 8.0,
    bool vpio = true,
    bool inline = false,
    String voice = '',
  }) async {
    await _hook();
    final Future<int> f = _channel
        .invokeMethod<dynamic>('prewarm', <String, dynamic>{
          'pitch': pitch,
          'vpio': vpio,
          'inline': inline,
          'voice': voice,
        })
        .then<int>((dynamic r) => r is num ? r.toInt() : 0,
            onError: (Object _) => 0);
    // 把预热任务记进 _warming：prewarm 自身在接听流程里最多只等 1.5s，
    // 不能让它和随后的 enable 各装一遍模型（两遍并发会卡在 @synchronized）。
    _warming = f.then<bool>((int rate) => rate > 0);
    try {
      return await f.timeout(const Duration(seconds: 6),
          onTimeout: () => 0);
    } catch (_) {
      return 0;
    }
  }

  /// 开启变声（同时开始采集）。pitch 单位是半音：+8 ≈ 男声变女声。
  /// [voice] 为空走 WSOLA 变调；传 mv_ 开头的音色 id 走端侧 MeanVC2（iOS 18+）。
  /// [inline] 为 true 时不自建 AVAudioEngine，改成挂在 Zego 自己的采集回调上处理，
  /// 整机只保留 Zego 一套音频 IO（这是"本机一起引擎就听不到对方"的正解）。
  /// 返回设备实际采集采样率（0 = 启动失败），Dart 侧据此选 Zego 帧参数。
  Future<int> enable({double pitch = 8.0, String voice = '', bool inline = false}) async {
    await _hook();
    // 有预热任务就先等它完成，保证接听后第一帧就是变声后的声音
    final Future<bool>? warming = _warming;
    if (warming != null) {
      // 冷装 103MB 模型在 A12 上可能要几秒；等预热的 native 任务真正结束，
      // 避免 enable 在它还没完成时就再发一次 switchVoice。
      await warming.timeout(const Duration(seconds: 12), onTimeout: () => false);
      _warming = null;
    }
    dynamic rate;
    try {
      // 模型已由 _warming 装载完时 enable 只做挂回调和复位；冷启动兜底放宽到
      // 10 秒，3 秒会把正在装载的一通判成失败并回退原声。
      rate = await _channel.invokeMethod<dynamic>(
        'enable',
        <String, dynamic>{'pitch': pitch, 'voice': voice, 'inline': inline},
      ).timeout(const Duration(seconds: 10));
    } catch (_) {
      return 0;
    }
    if (rate is int) return rate;
    if (rate is num) return rate.toInt();
    return 0;
  }

  /// 通话中切换音色。返回 true 表示端侧 MeanVC2 模型装载成功。
  Future<bool> setVoice(String voice) async {
    await _hook();
    try {
      final int? ok = await _channel.invokeMethod<int>(
        'setVoice',
        <String, dynamic>{'voice': voice},
      );
      return ok == 1;
    } catch (_) {
      return false;
    }
  }

  /// 音频链路一次性快照（权限/会话/路由/引擎采样率），排查用
  Future<Map<String, dynamic>> audioInfo() async {
    try {
      final Map<String, dynamic>? m =
          await _channel.invokeMapMethod<String, dynamic>('audioInfo');
      return m ?? <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  /// 当前设备是否支持端侧 MeanVC2（iOS 18+）。低版本返回 false。
  Future<bool> meanvcAvailable() async {
    try {
      final int? ok = await _channel.invokeMethod<int>('meanvcAvailable');
      return ok == 1;
    } catch (_) {
      return false;
    }
  }

  /// 实时改音调，范围 -12 ~ 12，0 为原声。
  Future<void> setPitch(double semitones) async {
    await _hook();
    await _channel.invokeMethod<void>(
      'setPitch',
      <String, dynamic>{'pitch': semitones},
    );
  }

  /// 降噪开关 / 等级（level 0 轻、1 标准、2 强）。通话中也能改。
  Future<void> setDenoise({bool on = true, int level = 1}) async {
    await _hook();
    try {
      await _channel.invokeMethod<void>('setDenoise', <String, dynamic>{
        'on': on ? 1 : 0,
        'level': level,
      });
    } catch (_) {}
  }

  /// v5.0.18：B 端近距离熄屏（原生电话同款，同步 4.0.56）。
  ///
  /// 开：贴脸关背光、抬手自动亮屏，熄灭期间触摸不生效；
  /// 关：立刻撤黑幕并还原原亮度。
  /// 只在 B 端通话态调用，挂断/退出必须成对关闭，否则普通页面也会贴脸黑屏。
  Future<void> setProximity({bool on = false}) async {
    try {
      await _channel.invokeMethod<void>('setProximity', <String, dynamic>{
        'on': on,
      });
    } catch (_) {}
  }

  /// 放一声 880Hz 自检音，验证本机输出链路（会话/路由/引擎）是否活着。
  Future<void> playProbe() async {
    try {
      await _channel.invokeMethod<void>('playProbe');
    } catch (_) {}
  }

  /// 立刻把音频会话抢回 PlayAndRecord/VoiceChat。
  ///
  /// 铃声走的是 audioplayers，它 stop 的时候会把自己那套会话关掉，
  /// 整个 App 会掉回 SoloAmbient，Zego 的播放和耳返同时哑掉。
  /// 接听流程里停完铃声马上调一次，剩下交给原生看门狗兜。
  Future<void> reassertSession() async {
    try {
      await _channel.invokeMethod<void>('reassertSession');
    } catch (_) {}
  }

  /// 开/关耳返：把自己的变声结果在本机放出来听。
  ///
  /// 走的是采集引擎自己的播放节点，和 Zego 的远端播放是两条独立通路，
  /// 所以能同时听到对方的声音和自己的变声效果。
  /// 外放时容易形成"麦克风收回音箱"的回授啸叫，测试建议戴耳机。
  Future<void> setSidetone({bool on = false, double volume = 0.6}) async {
    await _hook();
    try {
      await _channel.invokeMethod<void>('setSidetone', <String, dynamic>{
        'on': on,
        'volume': volume,
      });
    } catch (_) {}
  }

  /// 实时改 MeanVC2 输出增益（0.6~2.4，越界忽略）。模型默认 1.0。
  Future<void> setGain(double gain) async {
    await _hook();
    try {
      await _channel.invokeMethod<void>('setGain', <String, dynamic>{
        'gain': gain,
      });
    } catch (_) {}
  }

  /// v40：免提开关。直接改共享 AVAudioSession 的输出端口覆盖：
  /// true = 扬声器外放，false = 回到听筒。返回原生是否设置成功。
  Future<bool> setSpeaker(bool on) async {
    await _hook();
    try {
      final bool? ok = await _channel.invokeMethod<bool>(
        'setSpeaker',
        <String, dynamic>{'on': on},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  // ---------------- v6.1：B 端本地服务器变声旁路 ----------------
  //
  // 采集 PCM 按 LSV1 发给同 WiFi 的 PC（pc-server 6.0），变声后的 PCM 回传，
  // 再走 Zego 自定义采集上行。开启期间端侧 MeanVC2 不要同时跑（会变两次声）。

  /// 返回 0 = 已启动；-1 参数错 / -2 socket 失败 / -3 线程失败
  Future<int> sidecarStart(String ip, int port) async {
    try {
      final int? rc = await _channel.invokeMethod<int>(
        'sidecarStart',
        <String, dynamic>{'ip': ip, 'port': port},
      );
      return rc ?? -1;
    } catch (_) {
      return -1;
    }
  }

  Future<void> sidecarStop() async {
    try {
      await _channel.invokeMethod<void>('sidecarStop');
    } catch (_) {}
  }

  /// active / tx / rx / drop / bufMs
  Future<Map<dynamic, dynamic>> sidecarStatus() async {
    try {
      final Map<dynamic, dynamic>? m =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('sidecarStatus');
      return m ?? <dynamic, dynamic>{};
    } catch (_) {
      return <dynamic, dynamic>{};
    }
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
    onPcm = null;
  }
}
