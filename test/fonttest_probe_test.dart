import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('dropdown probe', (WidgetTester tester) async {
    Future<void> load(String fam, String path) async {
      final File f = File(path);
      if (!f.existsSync()) return;
      final FontLoader l = FontLoader(fam);
      l.addFont(Future<ByteData>.value(ByteData.view(f.readAsBytesSync().buffer)));
      await l.load();
    }
    await load('DejaVu', '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf');
    await load('CJKSC', '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc');
    tester.view.physicalSize = const Size(600, 300);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(fontFamily: 'DejaVu', fontFamilyFallback: const <String>['CJKSC']),
      home: Scaffold(backgroundColor: const Color(0xFF14100F), body: Column(children: <Widget>[
        const Text('线路 · 3522 直接文本', style: TextStyle(color: Colors.white, fontSize: 13)),
        SizedBox(
          width: 200,
          child: DropdownButton<int>(
            value: 0,
            isDense: true,
            isExpanded: true,
            style: const TextStyle(color: Colors.white, fontSize: 13),
            items: const <DropdownMenuItem<int>>[
              DropdownMenuItem<int>(value: 0, child: Text('线路 · 3522')),
            ],
            onChanged: (int? _) {},
          ),
        ),
      ])),
    ));
    await tester.pumpAndSettle();
    await expectLater(find.byType(Scaffold), matchesGoldenFile('/tmp/dd.png'));
  });
}
