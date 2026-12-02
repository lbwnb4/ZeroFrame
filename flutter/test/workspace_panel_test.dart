import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/workspace_panel.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('A narrow workspace panel keeps its connection action usable',
      (tester) async {
    var connected = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 280,
          child: WorkspacePanel(
            icon: Icons.devices_outlined,
            title: 'Control Remote Desktop',
            child: FilledButton(
              onPressed: () => connected = true,
              child: const Text('Connect'),
            ),
          ),
        ),
      ),
    ));
    expect(find.text('Control Remote Desktop'), findsOneWidget);
    await tester.tap(find.text('Connect'));
    expect(connected, isTrue);
    expect(tester.takeException(), isNull);
  });
}
