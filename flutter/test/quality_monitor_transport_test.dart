import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/overlay.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  @override
  String translate({required String name, required String locale, dynamic hint}) =>
      name;

  @override
  Future<bool?> sessionGetToggleOption(
          {required UuidValue sessionId, required String arg, dynamic hint}) async =>
      true;
}

class _PeerState extends Fake implements FfiModel {
  @override
  final pi = PeerInfo();
}

class _Session extends Fake implements FFI {
  @override
  final ffiModel = _PeerState();
}

void main() {
  testWidgets('monitor shows the active route and passes through mouse input',
      (tester) async {
    platformFFI.setBindingForTesting(_Binding());
    final session = _Session();
    final monitor = QualityMonitorModel(WeakReference<FFI>(session));
    await monitor.checkShowQualityMonitor(const Uuid().v4obj());
    monitor.updateConnectionMode(true, 'TCP');
    var exits = 0;
    var clicks = 0;

    await tester.pumpWidget(MaterialApp(
      home: Stack(children: [
        Positioned.fill(
          child: MouseRegion(
            onExit: (_) => exits++,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (_) => clicks++,
              child: const SizedBox.expand(),
            ),
          ),
        ),
        Positioned(top: 10, right: 10, child: QualityMonitor(monitor)),
      ]),
    ));
    expect(find.text('TCP · Direct Connection'), findsOneWidget);

    monitor.updateQualityStatus({
      'speed': '500kB/s',
      'received_fps': '{"0":75}',
      'hardware_decode': '{"0":true}',
    });
    await tester.pump();
    expect(find.text('Hardware Decoding'), findsOneWidget);
    expect(find.text('75'), findsOneWidget);
    expect(find.text('4.10 Mbps'), findsOneWidget);
    monitor.updateQualityStatus({'delay': '5'});
    expect(monitor.data.decoding, 'Hardware Decoding');
    monitor.updateQualityStatus({
      'speed': '50kB/s',
      'received_fps': '{"0":71}',
      'hardware_decode': '{"0":false}',
    });
    await tester.pump();
    expect(find.text('Software Decoding'), findsOneWidget);
    expect(find.text('410 kbps'), findsOneWidget);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(100, 100));
    await tester.pump();
    final overlayPoint = tester.getCenter(find.text('TCP · Direct Connection'));
    await mouse.moveTo(overlayPoint);
    await mouse.down(overlayPoint);
    await mouse.up();
    await tester.pump();
    expect(exits, 0);
    expect(clicks, 1);

    monitor.updateConnectionMode(false, 'Relay');
    await tester.pump();
    expect(find.text('TCP · Relay Connection'), findsOneWidget);
    expect(find.text('TCP · Direct Connection'), findsNothing);

    monitor.updateConnectionMode(false, 'RelayUDP');
    await tester.pump();
    expect(find.text('UDP / QUIC · Relay Connection'), findsOneWidget);

    monitor.updateConnectionMode(false, 'WebRTC');
    await tester.pump();
    expect(find.text('WebRTC / TURN · Relay Connection'), findsOneWidget);

    monitor.updateConnectionMode(null);
    await tester.pump();
    expect(find.text('WebRTC / TURN · Relay Connection'), findsNothing);
    await mouse.removePointer();
  });
}
