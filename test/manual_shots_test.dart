import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ios_voice_controller/app_fonts.dart';
import 'package:ios_voice_controller/b_call_screen.dart';
import 'package:ios_voice_controller/dialer_screen.dart';
import 'package:ios_voice_controller/records_screen.dart';
import 'package:ios_voice_controller/zego_service.dart';

/// 用真实界面代码渲染 5.0.23 的几张「说明书配图」。
/// 输出 1242×2208（iPhone XR/6 Plus 尺寸族）PNG 到 out_shots/。
void main() {
  const String sf = '/tmp/sfpro';
  const String cjk = '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc';
  const String material =
      '/home/user/fl/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
  const String cupertino =
      '/home/user/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.8/assets/CupertinoIcons.ttf';

  Future<void> load(String family, List<String> paths) async {
    final FontLoader loader = FontLoader(family);
    for (final String p in paths) {
      final File f = File(p);
      if (!f.existsSync()) continue;
      loader.addFont(Future<ByteData>.value(ByteData.view(f.readAsBytesSync().buffer)));
    }
    await loader.load();
  }

  Future<void> loadFonts() async {
    // 测试机没有 iOS 的系统中文回退，把中文字形一起挂到 SF 家族上，
    // 否则中文会渲成豆腐块（真机上由系统回退自动解决）。
    await load('.SF UI Display', <String>[
      '$sf/SF-Pro-Display-Regular.otf',
      '$sf/SF-Pro-Display-Medium.otf',
      '$sf/SF-Pro-Text-Semibold.otf',
      cjk,
    ]);
    await load('.SF UI Text', <String>[
      '$sf/SF-Pro-Text-Regular.otf',
      '$sf/SF-Pro-Text-Semibold.otf',
      cjk,
    ]);
    await load('PingFang SC', <String>[cjk]);
    await load('packages/cupertino_icons/CupertinoIcons', <String>[cupertino]);
    await load('CupertinoIcons', <String>[cupertino]);
    await load('MaterialIcons', <String>[material]);
  }


  /// 与 main.dart 里 MyApp 完全一致的字体主题，否则测试环境没有 iOS 系统字体，
  /// 中文会渲成豆腐块。
  ThemeData darkTheme() => ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        fontFamily: AppFonts.family,
        fontFamilyFallback: AppFonts.fallback,
        splashFactory: NoSplash.splashFactory,
        colorScheme: const ColorScheme.dark(primary: Color(0xFF0A84FF)),
      );

  ThemeData lightTheme() => ThemeData(
        brightness: Brightness.light,
        scaffoldBackgroundColor: Colors.white,
        fontFamily: AppFonts.family,
        fontFamilyFallback: AppFonts.fallback,
        splashFactory: NoSplash.splashFactory,
        colorScheme: const ColorScheme.light(primary: Color(0xFF007AFF)),
      );

  void size(WidgetTester tester) {
    tester.view.physicalSize = const Size(1242, 2208);
    tester.view.devicePixelRatio = 3.0;
    tester.view.padding = const FakeViewPadding(top: 60);
    addTearDown(tester.view.reset);
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      for (final Element e in find.byType(Image).evaluate()) {
        final Image img = e.widget as Image;
        await precacheImage(img.image, e);
      }
    });
    await tester.pumpAndSettle();
  }

  testWidgets('A 端 拨号盘', (WidgetTester tester) async {
    await loadFonts();
    final List<Map<String, Object>> records = <Map<String, Object>>[
      <String, Object>{
        'id': '1',
        'number': '10086',
        'time': DateTime.now().millisecondsSinceEpoch - 3600000,
        'duration': 11,
        'answered': true,
        'direction': 'out',
      },
      <String, Object>{
        'id': '2',
        'number': '13800138000',
        'time': DateTime.now().millisecondsSinceEpoch - 7200000,
        'duration': 64,
        'answered': true,
        'direction': 'in',
      },
    ];
    SharedPreferences.setMockInitialValues(<String, Object>{
      'call_records': records.map((Map<String, Object> e) => jsonEncode(e)).toList(),
    });
    size(tester);
    await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: lightTheme(),
        home: const DialerScreen()));
    await settle(tester);
    for (final String k in <String>['1', '0', '0', '8', '6']) {
      await tester.tap(find.text(k).first);
      await tester.pump();
    }
    await settle(tester);
    await expectLater(
        find.byType(MaterialApp), matchesGoldenFile('out_shots/A_dialer.png'));
  });

  testWidgets('A 端 最近通话', (WidgetTester tester) async {
    await loadFonts();
    final List<Map<String, Object>> records = <Map<String, Object>>[
      <String, Object>{
        'id': '1',
        'number': '10086',
        'time': DateTime.now().millisecondsSinceEpoch - 600000,
        'duration': 11,
        'answered': true,
        'direction': 'out',
      },
      <String, Object>{
        'id': '2',
        'number': '13800138000',
        'time': DateTime.now().millisecondsSinceEpoch - 5400000,
        'duration': 64,
        'answered': true,
        'direction': 'in',
      },
      <String, Object>{
        'id': '3',
        'number': '18612345678',
        'time': DateTime.now().millisecondsSinceEpoch - 86400000,
        'duration': 132,
        'answered': true,
        'direction': 'out',
      },
    ];
    SharedPreferences.setMockInitialValues(<String, Object>{
      'call_records': records.map((Map<String, Object> e) => jsonEncode(e)).toList(),
    });
    size(tester);
    await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: lightTheme(),
        home: const RecordsScreen()));
    await settle(tester);
    await expectLater(
        find.byType(MaterialApp), matchesGoldenFile('out_shots/A_recents.png'));
  });

  testWidgets('B 端 首屏（等待来电）', (WidgetTester tester) async {
    await loadFonts();
    SharedPreferences.setMockInitialValues(<String, Object>{'role': 'B'});
    size(tester);
    await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: darkTheme(),
        home: MediaQuery(
          data: const MediaQueryData(
              platformBrightness: Brightness.dark, size: Size(414, 736)),
          child: const BCallScreen(),
        )));
    await settle(tester);
    tester.takeException();
    await expectLater(
        find.byType(MaterialApp), matchesGoldenFile('out_shots/B_idle.png'));
  });

  testWidgets('B 端 来电中', (WidgetTester tester) async {
    await loadFonts();
    SharedPreferences.setMockInitialValues(<String, Object>{'role': 'B'});
    size(tester);
    await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: darkTheme(),
        home: MediaQuery(
          data: const MediaQueryData(
              platformBrightness: Brightness.dark, size: Size(414, 736)),
          child: const BCallScreen(),
        )));
    await settle(tester);
    tester.takeException();
    // 直接喂一条邀请信令，走真实来电分支
    ZegoService().onSignalReceived?.call(<String, dynamic>{
      'type': 'invite',
      'number': '13800138000',
      'attribution': '山东 烟台 移动',
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    tester.takeException();
    await expectLater(
        find.byType(MaterialApp), matchesGoldenFile('out_shots/B_incoming.png'));
  });
}
