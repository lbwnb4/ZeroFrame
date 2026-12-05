import 'dart:typed_data';

import 'package:flutter_hbb/common/native_notifier.dart';
import 'package:flutter_hbb/common/remoteplay_directory.dart';
import 'package:flutter_hbb/common/screen_watchdog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ScreenWatchdog evaluator', () {
    WatchdogTaskItem makeTask({
      required String mode,
      int idleSeconds = 60,
      String processName = '',
      String windowTitle = '',
      String note = '跑训练',
    }) {
      return WatchdogTaskItem(
        taskId: 'wd_test_1',
        deviceId: '100001',
        deviceName: 'Dorm-PC',
        mode: mode,
        region: const WatchdogRegion(),
        windowTitle: windowTitle,
        idleSeconds: idleSeconds,
        processName: processName,
        note: note,
        active: true,
        createdAt: 0,
      );
    }

    test('screen_change ignores static frames and fires after 2 changed frames', () {
      final t0 = DateTime(2026, 12, 5, 15, 0, 0);
      final eval = WatchdogTaskEvaluator(makeTask(mode: 'screen_change'), t0);
      final frameA = Uint8List.fromList(List.filled(64, 40));
      final frameB = Uint8List.fromList(List.filled(64, 120));

      expect(eval.evaluateFrame(frameA, t0), isNull);
      expect(eval.evaluateFrame(frameA, t0.add(const Duration(seconds: 3))), isNull);
      // 1st change confirms stability; 2nd consecutive change triggers.
      expect(eval.evaluateFrame(frameB, t0.add(const Duration(seconds: 6))), isNull);
      final msg = eval.evaluateFrame(frameB, t0.add(const Duration(seconds: 9)));
      expect(msg, isNotNull);
      expect(msg, contains('跑训练'));
    });

    test('screen_idle resets on motion and fires once static exceeds idleSeconds', () {
      final t0 = DateTime(2026, 12, 5, 15, 0, 0);
      final eval = WatchdogTaskEvaluator(
        makeTask(mode: 'screen_idle', idleSeconds: 60),
        t0,
      );
      final frameA = Uint8List.fromList(List.filled(64, 30));
      final frameB = Uint8List.fromList(List.filled(64, 90));

      expect(eval.evaluateFrame(frameA, t0), isNull);
      expect(eval.evaluateFrame(frameA, t0.add(const Duration(seconds: 40))), isNull);
      // Motion resets the idle clock at t=50s.
      expect(eval.evaluateFrame(frameB, t0.add(const Duration(seconds: 50))), isNull);
      expect(eval.evaluateFrame(frameB, t0.add(const Duration(seconds: 100))), isNull);
      final msg = eval.evaluateFrame(frameB, t0.add(const Duration(seconds: 112)));
      expect(msg, isNotNull);
      expect(msg, contains('静止'));
    });

    test('process_exit fires when running process stops', () {
      final eval = WatchdogTaskEvaluator(
        makeTask(mode: 'process_exit', processName: 'python'),
        DateTime.now(),
      );
      expect(eval.evaluateProcessRunning(true), isNull);
      final msg = eval.evaluateProcessRunning(false);
      expect(msg, isNotNull);
      expect(msg, contains('python.exe'));
    });

    test('sanitizeProcessName strips unsafe chars and ensures .exe suffix', () {
      expect(sanitizeProcessName('python'), 'python.exe');
      expect(sanitizeProcessName('StarRail.exe'), 'StarRail.exe');
      expect(sanitizeProcessName('foo;calc.exe'), 'foocalc.exe');
    });

    test('NativeNotifier escapes XML special characters safely', () {
      expect(
        NativeNotifier.escapeXml('A & B <test> "quoted"'),
        'A &amp; B &lt;test&gt; &quot;quoted&quot;',
      );
    });

    test('matchWindowByTitle prefers exact match then case-insensitive substring', () {
      final list = [
        'train.py - Visual Studio Code',
        'Visual Studio Code',
        'Windows PowerShell',
      ];
      expect(
        matchWindowByTitle('visual studio code', list, (s) => s),
        'Visual Studio Code',
      );
      expect(
        matchWindowByTitle('powershell', list, (s) => s),
        'Windows PowerShell',
      );
      expect(matchWindowByTitle('blender', list, (s) => s), isNull);
    });

    test('single-window task fires alert when locked window closes', () {
      final t0 = DateTime(2026, 12, 5, 16, 0, 0);
      final eval = WatchdogTaskEvaluator(
        makeTask(
          mode: 'screen_idle',
          windowTitle: 'Blender',
          note: '渲染任务',
        ),
        t0,
      );
      expect(eval.evaluateWindowMissing(), isNull);
      final msg = eval.evaluateWindowMissing();
      expect(msg, isNotNull);
      expect(msg, contains('Blender'));
      expect(msg, contains('已关闭'));
    });
  });
}
