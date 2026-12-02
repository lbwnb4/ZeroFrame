import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/remoteplay_workspace.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shows the complete local ID and exposes copy and edit',
      (tester) async {
    var copied = false;
    var editing = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: LocalDeviceIdCard(
          id: '01234567',
          expiry: '永久有效',
          saving: false,
          onCopy: () => copied = true,
          onEdit: () => editing = true,
        ),
      ),
    ));

    expect(find.text('本机设备 ID'), findsOneWidget);
    expect(find.text('01234567'), findsOneWidget);
    expect(find.text('永久有效'), findsOneWidget);
    await tester.tap(find.byTooltip('复制设备 ID'));
    await tester.tap(find.text('修改设备 ID 与有效期'));
    expect(copied, isTrue);
    expect(editing, isTrue);
  });

  testWidgets('allows editing before the local ID has loaded', (tester) async {
    var editing = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: LocalDeviceIdCard(
          id: '',
          expiry: '永久有效',
          saving: false,
          onCopy: () {},
          onEdit: () => editing = true,
        ),
      ),
    ));

    expect(find.text('正在读取本机设备 ID…'), findsOneWidget);
    expect(find.byTooltip('复制设备 ID'), findsNothing);
    await tester.tap(find.text('修改设备 ID 与有效期'));
    expect(editing, isTrue);
  });
}
