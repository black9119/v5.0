import 'dart:io';

import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'b_call_screen.dart';
import 'dialer_screen.dart';
import 'globals.dart';
import 'p2p_service.dart';
import 'zego_service.dart';
import 'package:rb_voice/rb_voice.dart';

const String kBuildTag = 'v5030+31-bonjourudp';


/// 无界面入口（AB_HEADLESS=1 时由原生侧 runWithEntrypoint 调用）
/// 不建任何界面：只做保活 + Zego 进房 + 推流，保证系统电话 App 才是唯一"看得见"的界面。
@pragma('vm:entry-point')
Future<void> abHeadless() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Globals.loadConfig();
  // v5.0.24：先探 P2P 角色（脚本已在设备上写死角色，B 端靠界面开关写文件）。
  // 必须在 ZegoService.init 之前，否则会先去建 Zego 引擎。
  await P2PService.instance.init();
  // 房间名跟着角色走：以前写死 A_User，B 端走无界面形态会进错房间，两端永远连不上
  final String user = Globals.currentRole == 'B' ? 'B_User' : 'A_User';
  RbVoice.instance.logf('===== headless 启动 构建=$kBuildTag role=${Globals.currentRole} 用户=$user =====');
  final ZegoService zego = ZegoService();
  // 首次启动时麦克风授权/音频会话可能还没就绪，init 会直接抛；以前只打一行日志就放弃，
  // 演示当场变成"没有声音"。改成有限次重试。
  for (int i = 1; i <= 10; i++) {
    try {
      await zego.init();
      await zego.loginRoom(user);
      await zego.startPublish();
      // P2P 模式下 init/loginRoom 都是空转（只起 VPIO），这里别再谎报"Zego 已进房"，
      // 免得事后看日志以为联网了
      final String tag = zego.p2pMode ? 'P2P 模式：VPIO 链路已就绪（未连 Zego）' : 'Zego 已进房($user)并开始推流';
      RbVoice.instance.logf('headless: $tag 第${i}次尝试成功');
      return;
    } catch (e) {
      RbVoice.instance.logf('headless: Zego 第${i}次启动失败 $e');
      if (i == 10) return;
      await Future<void>.delayed(const Duration(seconds: 3));
    }
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Globals.loadConfig();
  await P2PService.instance.init();
  // 构建标记：每次拉日志第一眼就能确认对方手机上装的是哪一版
  RbVoice.instance.logf('===== App 启动 构建=$kBuildTag =====');
  RbVoice.instance.logf('系统 ${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
  RbVoice.instance.logf(
      'P2P 通道 enabled=${P2PService.instance.enabled} role=${P2PService.instance.role} '
      'connected=${P2PService.instance.connected} 抖动目标=${P2PService.instance.jitterMs}ms');
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '电话',
      debugShowCheckedModeBanner: false,
      // 自适应深浅色：iOS 12 无深色模式恒走 light（白色），
      // iOS 18 跟随系统在 light/darkTheme 间自动切换。
      theme: ThemeData(
        brightness: Brightness.light,
        scaffoldBackgroundColor: Colors.white,
        // 100% SF 字形：useSF=true 时用打包的 SF Pro Text，中文回退苹方
        fontFamily: AppFonts.family,
        fontFamilyFallback: AppFonts.fallback,
        // 关掉 Material 水波纹，避免破坏 iOS 观感
        splashFactory: NoSplash.splashFactory,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        colorScheme: const ColorScheme.light(primary: Color(0xFF007AFF)),
        snackBarTheme: const SnackBarThemeData(
          backgroundColor: Color(0xFF2C2C2E),
          contentTextStyle: TextStyle(color: Colors.white, fontSize: 14),
        ),
      ),
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        fontFamily: AppFonts.family,
        fontFamilyFallback: AppFonts.fallback,
        splashFactory: NoSplash.splashFactory,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        colorScheme: const ColorScheme.dark(primary: Color(0xFF0A84FF)),
        snackBarTheme: const SnackBarThemeData(
          backgroundColor: Color(0xFF2C2C2E),
          contentTextStyle: TextStyle(color: Colors.white, fontSize: 14),
        ),
      ),
      home: Globals.currentRole == 'B'
          ? const BCallScreen()
          : const DialerScreen(),
    );
  }
}
