import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/remoteplay_workspace.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the narrow connection page defaults to remote control',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 568));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final id = TextEditingController(text: '01234567');
    addTearDown(id.dispose);
    final requests = <(RemoteConnectionMode, RemoteConnectionAuth, String)>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: RemoteConnectionCard(
          idController: id,
          desktop: false,
          onConnect: (mode, auth, password) =>
              requests.add((mode, auth, password)),
        ),
      ),
    ));

    expect(find.byType(TextFormField), findsNWidgets(2));
    expect(find.text('文件传输'), findsNothing);
    expect(find.text('自定义密码'), findsNothing);
    await tester.tap(find.text('连接'));
    expect(requests, [
      (RemoteConnectionMode.desktop, RemoteConnectionAuth.deviceId, ''),
    ]);
  });

  testWidgets('entering a password on the card uses custom password directly',
      (tester) async {
    final id = TextEditingController(text: '01234567');
    addTearDown(id.dispose);
    final requests = <(RemoteConnectionMode, RemoteConnectionAuth, String)>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: RemoteConnectionCard(
          idController: id,
          desktop: true,
          onConnect: (mode, auth, password) =>
              requests.add((mode, auth, password)),
        ),
      ),
    ));

    await tester.enterText(find.byType(TextFormField).at(1), 'direct-pass');
    await tester.tap(find.text('连接'));
    expect(requests, [
      (
        RemoteConnectionMode.desktop,
        RemoteConnectionAuth.customPassword,
        'direct-pass'
      ),
    ]);
  });

  testWidgets('file transfer and password authentication work from options',
      (tester) async {
    final id = TextEditingController(text: '01234567');
    addTearDown(id.dispose);
    final requests = <(RemoteConnectionMode, RemoteConnectionAuth, String)>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: RemoteConnectionCard(
          idController: id,
          desktop: true,
          onConnect: (mode, auth, password) =>
              requests.add((mode, auth, password)),
        ),
      ),
    ));

    await tester.tap(find.text('连接选项'));
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    await tester.tap(find.text('远程控制'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('终端').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('请求对方确认'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自定义密码').last);
    await tester.pumpAndSettle();
    await tester.enterText(
        find.descendant(of: dialog, matching: find.byType(TextFormField)),
        'test-password');
    await tester.tap(find.descendant(of: dialog, matching: find.text('连接')));
    await tester.pumpAndSettle();

    expect(requests, [
      (
        RemoteConnectionMode.terminal,
        RemoteConnectionAuth.customPassword,
        'test-password'
      ),
    ]);
    expect(find.byType(TextFormField), findsNWidgets(2));
  });
}
