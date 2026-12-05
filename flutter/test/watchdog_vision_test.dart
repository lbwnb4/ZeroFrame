import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_hbb/common/remoteplay_directory.dart';
import 'package:flutter_hbb/common/screen_watchdog.dart';
import 'package:flutter_test/flutter_test.dart';

WatchdogRgbFrame makeSolidFrame(int w, int h, int r, int g, int b) {
  final rgb = Uint8List(w * h * 3);
  for (var i = 0; i < w * h; i++) {
    final off = i * 3;
    rgb[off] = r;
    rgb[off + 1] = g;
    rgb[off + 2] = b;
  }
  return WatchdogRgbFrame(width: w, height: h, rgb: rgb);
}

void drawRect(
  WatchdogRgbFrame frame,
  int x0,
  int y0,
  int rw,
  int rh,
  int r,
  int g,
  int b,
) {
  for (var y = y0; y < math.min(frame.height, y0 + rh); y++) {
    for (var x = x0; x < math.min(frame.width, x0 + rw); x++) {
      final off = (y * frame.width + x) * 3;
      frame.rgb[off] = r;
      frame.rgb[off + 1] = g;
      frame.rgb[off + 2] = b;
    }
  }
}

WatchdogRgbFrame cloneFrame(WatchdogRgbFrame src) => WatchdogRgbFrame(
      width: src.width,
      height: src.height,
      rgb: Uint8List.fromList(src.rgb),
    );

WatchdogTaskItem makeVisionTask({
  required String mode,
  int idleSeconds = 30,
  String sensitivity = 'high',
  bool learnBackground = false,
  String windowTitle = '',
  String note = '',
}) {
  return WatchdogTaskItem(
    taskId: 'wd_vis_1',
    deviceId: '40314291',
    deviceName: 'MyPC',
    mode: mode,
    region: const WatchdogRegion(),
    windowTitle: windowTitle,
    sensitivity: sensitivity,
    learnBackground: learnBackground,
    idleSeconds: idleSeconds,
    processName: '',
    note: note,
    active: true,
    createdAt: 0,
  );
}

void main() {
  group('MicroTileVisionEngine real-world scenarios', () {
    test('1. Premiere Pro thin 2px slow blue progress bar keeps idle alive and fires on stop', () {
      const w = 320;
      const h = 180;
      final t0 = DateTime(2026, 12, 5, 20, 0, 0);
      final eval = WatchdogTaskEvaluator(
        makeVisionTask(
          mode: 'screen_idle',
          idleSeconds: 24,
          sensitivity: 'high',
          windowTitle: 'Adobe Premiere Pro',
          note: 'PR导出',
        ),
        t0,
      );

      // Dark gray PR UI background with a 2px-tall blue progress bar slowly advancing.
      WatchdogRgbFrame barFrame(int progressPx) {
        final f = makeSolidFrame(w, h, 34, 34, 36);
        drawRect(f, 20, 150, 260, 2, 55, 55, 60); // bar track
        if (progressPx > 0) {
          drawRect(f, 20, 150, progressPx, 2, 42, 138, 245); // blue fill
        }
        return f;
      }

      // Tick 0: initial bar at 10px.
      expect(eval.evaluateRgbFrame(barFrame(10), t0), isNull);

      // Advance bar slowly (+4px every 6s) for 48s (> idleSeconds=24s): must NOT fire early!
      var barPx = 10;
      for (var sec = 3; sec <= 48; sec += 3) {
        if (sec % 6 == 0) barPx += 4;
        final res = eval.evaluateRgbFrame(
          barFrame(barPx),
          t0.add(Duration(seconds: sec)),
        );
        expect(res, isNull, reason: 'False idle at t=${sec}s while PR bar is still moving');
      }

      // Now export finishes at barPx; screen stops moving for 27s -> must fire!
      String? fired;
      for (var sec = 51; sec <= 81; sec += 3) {
        fired = eval.evaluateRgbFrame(
          barFrame(barPx),
          t0.add(Duration(seconds: sec)),
        );
        if (fired != null) break;
      }
      expect(fired, isNotNull);
      expect(fired, contains('PR导出'));
      expect(fired, contains('静止'));
    });

    test('2. Isoluminant tiny red -> green status LED triggers immediately', () {
      const w = 256;
      const h = 144;
      final t0 = DateTime(2026, 12, 5, 20, 10, 0);
      final eval = WatchdogTaskEvaluator(
        makeVisionTask(
          mode: 'screen_change',
          sensitivity: 'high',
          note: '状态灯变绿',
        ),
        t0,
      );

      // Red (180, 70, 70) and Green (70, 135, 70) have nearly identical luma (~103),
      // so grayscale detectors miss them, while RGB L-infinity sees delta = 110!
      final redLed = makeSolidFrame(w, h, 24, 24, 28);
      drawRect(redLed, 200, 12, 6, 6, 180, 70, 70);

      final greenLed = makeSolidFrame(w, h, 24, 24, 28);
      drawRect(greenLed, 200, 12, 6, 6, 70, 135, 70);

      expect(eval.evaluateRgbFrame(redLed, t0), isNull);
      expect(eval.evaluateRgbFrame(redLed, t0.add(const Duration(seconds: 3))), isNull);
      // 1st changed frame builds persistence candidate; 2nd confirms persistent switch.
      expect(eval.evaluateRgbFrame(greenLed, t0.add(const Duration(seconds: 6))), isNull);
      final msg = eval.evaluateRgbFrame(greenLed, t0.add(const Duration(seconds: 9)));
      expect(msg, isNotNull);
      expect(msg, contains('状态灯变绿'));
    });

    test('3. Drifting snow/starfield particles do NOT false-trigger screen_change or block screen_idle', () {
      const w = 256;
      const h = 144;
      final t0 = DateTime(2026, 12, 5, 20, 20, 0);
      final rng = math.Random(42);

      WatchdogRgbFrame snowFrame() {
        final f = makeSolidFrame(w, h, 16, 18, 22);
        // Scatter 16 random drifting 2x2 white snow particles per frame.
        for (var i = 0; i < 16; i++) {
          final sx = rng.nextInt(w - 4);
          final sy = rng.nextInt(h - 4);
          drawRect(f, sx, sy, 2, 2, 220, 225, 235);
        }
        return f;
      }

      // A) screen_change must NOT false-trigger on drifting snow.
      final changeEval = WatchdogTaskEvaluator(
        makeVisionTask(mode: 'screen_change', sensitivity: 'high'),
        t0,
      );
      for (var sec = 0; sec <= 30; sec += 3) {
        final msg = changeEval.evaluateRgbFrame(
          snowFrame(),
          t0.add(Duration(seconds: sec)),
        );
        expect(msg, isNull, reason: 'Snow caused false change alert at ${sec}s');
      }

      // B) screen_idle must still detect static window despite drifting snow.
      final idleEval = WatchdogTaskEvaluator(
        makeVisionTask(mode: 'screen_idle', idleSeconds: 18, sensitivity: 'high'),
        t0,
      );
      String? idleMsg;
      for (var sec = 0; sec <= 30; sec += 3) {
        idleMsg = idleEval.evaluateRgbFrame(
          snowFrame(),
          t0.add(Duration(seconds: sec)),
        );
        if (idleMsg != null) break;
      }
      expect(idleMsg, isNotNull);
    });

    test('4. Blinking text cursor (A -> B -> A -> B) is suppressed by cyclic oscillation filter', () {
      const w = 160;
      const h = 96;
      final t0 = DateTime(2026, 12, 5, 20, 30, 0);

      final cursorOff = makeSolidFrame(w, h, 20, 20, 24);
      final cursorOn = makeSolidFrame(w, h, 20, 20, 24);
      drawRect(cursorOn, 40, 40, 3, 14, 235, 235, 240);

      final changeEval = WatchdogTaskEvaluator(
        makeVisionTask(mode: 'screen_change', sensitivity: 'high'),
        t0,
      );
      for (var i = 0; i < 10; i++) {
        final f = i.isEven ? cursorOff : cursorOn;
        final msg = changeEval.evaluateRgbFrame(
          f,
          t0.add(Duration(seconds: i * 3)),
        );
        expect(msg, isNull, reason: 'Blinking cursor falsely triggered at tick $i');
      }
    });

    test('5. Codex/AI Thinking micro-counter keeps idle alive, then fires on stop; AI reply fires under snow', () {
      const w = 256;
      const h = 144;
      final t0 = DateTime(2026, 12, 5, 20, 40, 0);

      // A) While Thinking micro-digits keep advancing in a small stationary box,
      // screen_idle stays alive; once finished and frozen, it triggers!
      final idleEval = WatchdogTaskEvaluator(
        makeVisionTask(
          mode: 'screen_idle',
          idleSeconds: 18,
          sensitivity: 'high',
          windowTitle: 'Codex',
        ),
        t0,
      );

      WatchdogRgbFrame thinkingFrame(int step) {
        final f = makeSolidFrame(w, h, 18, 19, 22);
        // Simulate changing digits inside a small 28x10 box at bottom-left.
        // Each tick draws a distinct stroke pattern (non-repeating like 11s->14s->17s).
        final xShift = (step * 3) % 16;
        drawRect(f, 16 + xShift, 120, 6, 8, 130, 135, 142);
        drawRect(f, 24, 120 + (step % 4), 8, 4, 135, 140, 148);
        return f;
      }

      for (var i = 0; i < 10; i++) {
        final msg = idleEval.evaluateRgbFrame(
          thinkingFrame(i),
          t0.add(Duration(seconds: i * 3)),
        );
        expect(msg, isNull, reason: 'Codex still thinking at tick $i');
      }

      // Codex finishes and frame stops changing -> fires after 18s.
      final doneFrame = makeSolidFrame(w, h, 18, 19, 22);
      drawRect(doneFrame, 16, 40, 140, 32, 220, 224, 230); // final reply block
      String? idleDoneMsg;
      for (var sec = 30; sec <= 66; sec += 3) {
        idleDoneMsg = idleEval.evaluateRgbFrame(
          doneFrame,
          t0.add(Duration(seconds: sec)),
        );
        if (idleDoneMsg != null) break;
      }
      expect(idleDoneMsg, isNotNull);
      expect(idleDoneMsg, contains('Codex'));

      // B) screen_change + background learning under drifting snow fires when AI outputs reply block.
      final rng = math.Random(7);
      WatchdogRgbFrame aiSnowFrame({required bool hasReply}) {
        final f = makeSolidFrame(w, h, 18, 19, 22);
        for (var i = 0; i < 12; i++) {
          drawRect(f, rng.nextInt(w - 3), rng.nextInt(h - 3), 2, 2, 210, 215, 225);
        }
        if (hasReply) {
          drawRect(f, 20, 48, 160, 24, 230, 235, 240);
        }
        return f;
      }

      final changeEval = WatchdogTaskEvaluator(
        makeVisionTask(
          mode: 'screen_change',
          sensitivity: 'high',
          learnBackground: true,
          note: 'Codex出结果',
        ),
        t0,
      );
      // Warmup (5 ticks) + 3 idle snow ticks: must NOT fire.
      for (var i = 0; i < 8; i++) {
        expect(
          changeEval.evaluateRgbFrame(
            aiSnowFrame(hasReply: false),
            t0.add(Duration(seconds: i * 3)),
          ),
          isNull,
        );
      }
      // AI outputs reply paragraph -> fires within 2 ticks!
      expect(
        changeEval.evaluateRgbFrame(
          aiSnowFrame(hasReply: true),
          t0.add(const Duration(seconds: 24)),
        ),
        isNull,
      );
      final replyMsg = changeEval.evaluateRgbFrame(
        aiSnowFrame(hasReply: true),
        t0.add(const Duration(seconds: 27)),
      );
      expect(replyMsg, isNotNull);
      expect(replyMsg, contains('Codex出结果'));
    });

    test('6. Dynamic background self-learning masks looping wallpaper and fires on quiet region', () {
      const w = 192;
      const h = 96;
      final t0 = DateTime(2026, 12, 5, 20, 50, 0);

      // Left half (x: 0..64) loops bright live wallpaper; right half is static app window.
      WatchdogRgbFrame wallpaperFrame(int tick, {bool rightPopup = false}) {
        final f = makeSolidFrame(w, h, 28, 30, 34);
        final phase = (tick * 45) % 200;
        drawRect(f, 0, 0, 64, h, 40 + phase, 80, 220 - phase);
        if (rightPopup) {
          drawRect(f, 110, 28, 48, 28, 240, 200, 70);
        }
        return f;
      }

      // A) screen_idle with learnBackground=true masks the looping left wallpaper and fires idle!
      final idleEval = WatchdogTaskEvaluator(
        makeVisionTask(
          mode: 'screen_idle',
          idleSeconds: 18,
          sensitivity: 'high',
          learnBackground: true,
          note: '动态壁纸抗干扰',
        ),
        t0,
      );
      String? idleMsg;
      for (var i = 0; i < 16; i++) {
        idleMsg = idleEval.evaluateRgbFrame(
          wallpaperFrame(i),
          t0.add(Duration(seconds: i * 3)),
        );
        if (idleMsg != null) break;
      }
      expect(idleMsg, isNotNull);
      expect(idleMsg, contains('动态壁纸抗干扰'));

      // B) screen_change with learnBackground=true ignores left wallpaper and fires on right popup!
      final changeEval = WatchdogTaskEvaluator(
        makeVisionTask(
          mode: 'screen_change',
          sensitivity: 'high',
          learnBackground: true,
        ),
        t0,
      );
      for (var i = 0; i < 8; i++) {
        expect(
          changeEval.evaluateRgbFrame(
            wallpaperFrame(i),
            t0.add(Duration(seconds: i * 3)),
          ),
          isNull,
        );
      }
      expect(
        changeEval.evaluateRgbFrame(
          wallpaperFrame(8, rightPopup: true),
          t0.add(const Duration(seconds: 24)),
        ),
        isNull,
      );
      final popupMsg = changeEval.evaluateRgbFrame(
        wallpaperFrame(9, rightPopup: true),
        t0.add(const Duration(seconds: 27)),
      );
      expect(popupMsg, isNotNull);
    });
  });
}
