import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ios_voice_controller/globals.dart';
import 'package:ios_voice_controller/ui_b_panels.dart';
import 'package:ios_voice_controller/zego_endpoint_store.dart';

/// 把 B 端「音色选择弹层」和「ID 控制面板」单独渲染成 PNG，用于改版前后对比。
///
/// 字体策略同 render_dialer_test：SF Pro（/tmp/sfpro，缺了就走回退）、
/// Noto Sans CJK 当苹方、Cupertino/Material 图标用 Flutter 自带的。
void main() {
  const String cjk = '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc';
  const String cupertino =
      '/home/user/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.8/assets/CupertinoIcons.ttf';
  const String material =
      '/home/user/flutter-sdk/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';

  Future<void> load(String family, List<String> paths) async {
    final FontLoader loader = FontLoader(family);
    bool any = false;
    for (final String p in paths) {
      final File f = File(p);
      if (!f.existsSync()) continue;
      any = true;
      loader.addFont(
          Future<ByteData>.value(ByteData.view(f.readAsBytesSync().buffer)));
    }
    if (!any) return;
    await loader.load();
  }

  setUpAll(() async {
    // 预览图只看布局与配色，正文字体用 DejaVu（拉丁/数字）+ Noto CJK（中文）。
    // 注意：族名不要用 '.SF UI Text' —— 无 SF 字体时 fontconfig 会把它匹配到一个
    // 缺字形的字体，中文和数字会变成豆腐块（踩过一次）。
    await load('DejaVu', <String>[
      '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
    ]);
    await load('CJKSC', <String>[cjk]);
    // Material 的 DropdownButton/TextField 内部用的是 Theme 里的 Roboto 文本样式，
    // 不注册 'Roboto' 的话那些控件里的字会全变成豆腐块（外面包着 theme.fontFamily 也没用）
    await load('Roboto', <String>[
      '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
    ]);
    // AppFonts 在 iOS 上用的是系统族名，预览环境把同样的字体注册到这些名字下，
    // 否则显式指定了 '.SF UI Text' 的控件会落回测试默认的 Ahem（每个字都是方块）
    // 注意：一个族名只能挂一个字体文件（挂了多个也只用第一个），
    // 所以拉丁族给 DejaVu、中文族给 Noto CJK，靠 fontFamilyFallback 串起来。
    for (final String fam in <String>['.SF UI Text', '.SF UI Display']) {
      await load(fam, <String>[
        '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
      ]);
    }
    await load('PingFang SC', <String>[cjk]);
    await load('packages/cupertino_icons/CupertinoIcons', <String>[cupertino]);
    await load('CupertinoIcons', <String>[cupertino]);
    await load('MaterialIcons', <String>[material]);
  });

  testWidgets('渲染音色选择弹层', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ZegoEndpointStore.debugReset();
    await ZegoEndpointStore.load();
    Globals.voiceModel = 'mv_linzhiling';
    Globals.autoVoiceEnabled = true;

    tester.view.physicalSize = const Size(1170, 1920);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        fontFamily: 'DejaVu',
        fontFamilyFallback: const <String>['CJKSC'],
      ),
      home: Scaffold(
        backgroundColor: const Color(0xFF14100F),
        body: Align(
          alignment: Alignment.bottomCenter,
          child: RepaintBoundary(
            child: VoicePickerSheet(
              onPick: (String _) {},
              onAutoChanged: (bool _) {},
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await expectLater(
      find.byType(VoicePickerSheet),
      matchesGoldenFile('goldens/b_voice_picker.png'),
    );
  });

  testWidgets('渲染 ID 控制面板（正常 / 切换失败两种状态）',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'zego_endpoints':
          '[{"n":"线路","a":491443522,"s":"f141828e865741eb46cccf86fb4667b5d808e4e02be0f214dcdcfbe622db4204"},'
              '{"n":"线路","a":771122334,"s":"aaaabbbbccccddddeeeeffff0000111122223333"},'
              '{"n":"线路","a":889900112,"s":"55556666777788889999000011112222"}]',
      'zego_endpoint_index': 0,
      'zego_endpoint_last_good': 0,
    });
    ZegoEndpointStore.debugReset();
    await ZegoEndpointStore.load();

    tester.view.physicalSize = const Size(1170, 560);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        fontFamily: 'DejaVu',
        fontFamilyFallback: const <String>['CJKSC'],
      ),
      home: Scaffold(
        backgroundColor: const Color(0xFF14100F),
        body: Align(
          alignment: Alignment.topCenter,
          child: RepaintBoundary(
            child: IdControlPanel(
              onSelect: (int _) {},
              onSave: (int _, String __) {},
              busyText: '双端在线才可切换',
              statusPhase: 'failed',
              statusText: '对端未同步，已回滚到上一条线路',
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // 面板本身是半透明玻璃底，必须截整页（深色背景）才能看到真实观感
    await expectLater(
      find.byType(Scaffold),
      matchesGoldenFile('goldens/b_id_panel.png'),
    );
  });
}
