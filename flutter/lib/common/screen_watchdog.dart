import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/android_keep_alive.dart';
import 'package:flutter_hbb/common/native_notifier.dart';
import 'package:flutter_hbb/common/remoteplay_directory.dart';
import 'package:get/get.dart';
import 'package:win32/win32.dart' as win32;

const int kWatchdogGridW = 32;
const int kWatchdogGridH = 18;
const double kWatchdogChangeThreshold = 6.5;

/// Computes mean absolute luma difference (0..255) between two sampled frames.
double computeFrameDelta(Uint8List a, Uint8List b) {
  final n = math.min(a.length, b.length);
  if (n == 0) return 0;
  var sum = 0;
  for (var i = 0; i < n; i++) {
    sum += (a[i] - b[i]).abs();
  }
  return sum / n;
}

/// Strictly validates a Windows process image name before passing to `tasklist`.
String sanitizeProcessName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final cleaned = trimmed.replaceAll(RegExp(r'[^a-zA-Z0-9._\- ]'), '');
  if (cleaned.isEmpty) return '';
  if (!cleaned.toLowerCase().endsWith('.exe')) {
    return '$cleaned.exe';
  }
  return cleaned;
}

const Set<String> _kIgnoredWindowTitles = {
  'program manager',
  'windows input experience',
  'windows 输入体验',
  'default ime',
  'msctfime ui',
  'microsoft text input application',
  'nvidia geforce overlay',
  'amd dvr overlay',
  'quick settings',
  '搜索',
  '开始',
  '通知中心',
  'olemainthreadwndname',
  '零帧远控',
  'zeroframe',
};

/// Returns true for system shell/IME/overlay window titles that should not be listed.
bool isWatchdogIgnoredWindowTitle(String raw) {
  final lower = raw.trim().toLowerCase();
  if (lower.isEmpty) return true;
  return _kIgnoredWindowTitles.contains(lower);
}

/// Matches a target window title against candidate windows (exact match first, then substring).
T? matchWindowByTitle<T>(
  String targetTitle,
  Iterable<T> candidates,
  String Function(T) titleOf,
) {
  final needle = targetTitle.trim().toLowerCase();
  if (needle.isEmpty) return null;
  T? partial;
  for (final cand in candidates) {
    final title = titleOf(cand).trim().toLowerCase();
    if (title.isEmpty) continue;
    if (title == needle) return cand;
    partial ??= title.contains(needle) ? cand : null;
  }
  return partial;
}

/// Pure, deterministic state machine for evaluating a single watchdog task.
class WatchdogTaskEvaluator {
  WatchdogTaskEvaluator(this.task, DateTime now) : _lastMotionAt = now;

  final WatchdogTaskItem task;
  Uint8List? _baseline;
  Uint8List? _previous;
  DateTime _lastMotionAt;
  int _consecutiveChanges = 0;
  bool _sawProcessRunning = false;
  int _missingProcessTicks = 0;
  int _missingWindowTicks = 0;

  String get _targetLabel =>
      task.windowTitle.isNotEmpty ? '窗口「${task.windowTitle}」' : '监控区域';

  /// Returns a non-null trigger description when the rule fires.
  String? evaluateFrame(Uint8List sample, DateTime now) {
    _missingWindowTicks = 0;
    if (task.mode == 'screen_change') {
      if (_baseline == null) {
        _baseline = Uint8List.fromList(sample);
        return null;
      }
      final delta = computeFrameDelta(_baseline!, sample);
      if (delta >= kWatchdogChangeThreshold) {
        _consecutiveChanges++;
        if (_consecutiveChanges >= 2) {
          final note = task.note.isNotEmpty ? '（${task.note}）' : '';
          return '$_targetLabel画面发生变化$note，请及时查看。';
        }
      } else {
        _consecutiveChanges = 0;
      }
      return null;
    }

    if (task.mode == 'screen_idle') {
      if (_previous == null) {
        _previous = Uint8List.fromList(sample);
        _lastMotionAt = now;
        return null;
      }
      final delta = computeFrameDelta(_previous!, sample);
      if (delta >= kWatchdogChangeThreshold) {
        _previous = Uint8List.fromList(sample);
        _lastMotionAt = now;
        return null;
      }
      final idleSec = now.difference(_lastMotionAt).inSeconds;
      if (idleSec >= task.idleSeconds) {
        final mins = (task.idleSeconds / 60).toStringAsFixed(
          task.idleSeconds % 60 == 0 ? 0 : 1,
        );
        final note = task.note.isNotEmpty ? '（${task.note}）' : '';
        return '$_targetLabel已持续静止超过 $mins 分钟$note，任务可能已完成或停止。';
      }
    }
    return null;
  }

  /// Returns a non-null trigger description when a locked target window disappears.
  String? evaluateWindowMissing() {
    if (task.windowTitle.isEmpty) return null;
    _missingWindowTicks++;
    if (_missingWindowTicks >= 2) {
      final note = task.note.isNotEmpty ? '（${task.note}）' : '';
      return '锁定窗口「${task.windowTitle}」已关闭或消失$note，请及时查看。';
    }
    return null;
  }

  /// Returns a non-null trigger description when `process_exit` fires.
  String? evaluateProcessRunning(bool running) {
    if (task.mode != 'process_exit') return null;
    if (running) {
      _sawProcessRunning = true;
      _missingProcessTicks = 0;
      return null;
    }
    _missingProcessTicks++;
    if (_sawProcessRunning || _missingProcessTicks >= 2) {
      final note = task.note.isNotEmpty ? '（${task.note}）' : '';
      final proc = sanitizeProcessName(task.processName);
      return '目标进程 $proc 已结束$note。';
    }
    return null;
  }
}

/// Captures a normalized desktop region on Windows into a compact 32x18 luma grid.
Uint8List? captureWindowsRegionLuma32x18(WatchdogRegion region) {
  if (kIsWeb || !Platform.isWindows) return null;
  final screenW = win32.GetSystemMetrics(win32.SYSTEM_METRICS_INDEX.SM_CXSCREEN);
  final screenH = win32.GetSystemMetrics(win32.SYSTEM_METRICS_INDEX.SM_CYSCREEN);
  if (screenW <= 0 || screenH <= 0) return null;

  final rx = (region.x * screenW).round().clamp(0, screenW - 1);
  final ry = (region.y * screenH).round().clamp(0, screenH - 1);
  final rw = (region.w * screenW).round().clamp(1, screenW - rx);
  final rh = (region.h * screenH).round().clamp(1, screenH - ry);

  final screenDC = win32.GetDC(0);
  if (screenDC == 0) return null;
  final memDC = win32.CreateCompatibleDC(screenDC);
  if (memDC == 0) {
    win32.ReleaseDC(0, screenDC);
    return null;
  }
  final bitmap = win32.CreateCompatibleBitmap(
    screenDC,
    kWatchdogGridW,
    kWatchdogGridH,
  );
  if (bitmap == 0) {
    win32.DeleteDC(memDC);
    win32.ReleaseDC(0, screenDC);
    return null;
  }

  final oldObj = win32.SelectObject(memDC, bitmap);
  final bmi = calloc<win32.BITMAPINFO>();
  final bufSize = kWatchdogGridW * kWatchdogGridH * 4;
  final pixels = calloc<Uint8>(bufSize);
  try {
    win32.SetStretchBltMode(memDC, win32.STRETCH_BLT_MODE.HALFTONE);
    final ok = win32.StretchBlt(
      memDC,
      0,
      0,
      kWatchdogGridW,
      kWatchdogGridH,
      screenDC,
      rx,
      ry,
      rw,
      rh,
      win32.ROP_CODE.SRCCOPY,
    );
    if (ok == 0) return null;

    bmi.ref.bmiHeader.biSize = sizeOf<win32.BITMAPINFOHEADER>();
    bmi.ref.bmiHeader.biWidth = kWatchdogGridW;
    bmi.ref.bmiHeader.biHeight = -kWatchdogGridH; // top-down
    bmi.ref.bmiHeader.biPlanes = 1;
    bmi.ref.bmiHeader.biBitCount = 32;
    bmi.ref.bmiHeader.biCompression = win32.BI_COMPRESSION.BI_RGB;

    final scanlines = win32.GetDIBits(
      memDC,
      bitmap,
      0,
      kWatchdogGridH,
      pixels,
      bmi,
      win32.DIB_USAGE.DIB_RGB_COLORS,
    );
    if (scanlines == 0) return null;

    final out = Uint8List(kWatchdogGridW * kWatchdogGridH);
    for (var i = 0; i < out.length; i++) {
      final base = i * 4;
      final b = pixels[base];
      final g = pixels[base + 1];
      final r = pixels[base + 2];
      out[i] = ((r * 77 + g * 150 + b * 29) >> 8);
    }
    return out;
  } catch (_) {
    return null;
  } finally {
    calloc.free(pixels);
    calloc.free(bmi);
    win32.SelectObject(memDC, oldObj);
    win32.DeleteObject(bitmap);
    win32.DeleteDC(memDC);
    win32.ReleaseDC(0, screenDC);
  }
}

const int _kPwRenderFullContent = 2;

List<({int hwnd, String title})> _enumerateWindowsEntries({
  bool includeMinimized = true,
}) {
  if (kIsWeb || !Platform.isWindows) return const [];
  final out = <({int hwnd, String title})>[];
  final rect = calloc<win32.RECT>();
  final cloaked = calloc<Uint32>();
  try {
    var hwnd = win32.GetTopWindow(0);
    var guard = 0;
    while (hwnd != 0 && guard++ < 4096) {
      if (win32.IsWindowVisible(hwnd) != 0) {
        final minimized = win32.IsIconic(hwnd) != 0;
        if (!minimized || includeMinimized) {
          final exStyle = win32.GetWindowLongPtr(
            hwnd,
            win32.WINDOW_LONG_PTR_INDEX.GWL_EXSTYLE,
          );
          final isToolWindow =
              (exStyle & win32.WINDOW_EX_STYLE.WS_EX_TOOLWINDOW) != 0;
          final isAppWindow =
              (exStyle & win32.WINDOW_EX_STYLE.WS_EX_APPWINDOW) != 0;
          final hasOwner =
              win32.GetWindow(hwnd, win32.GET_WINDOW_CMD.GW_OWNER) != 0;
          if (!isToolWindow && (!hasOwner || isAppWindow)) {
            cloaked.value = 0;
            final hr = win32.DwmGetWindowAttribute(
              hwnd,
              win32.DWMWINDOWATTRIBUTE.DWMWA_CLOAKED,
              cloaked,
              sizeOf<Uint32>(),
            );
            final isCloaked = hr == 0 && cloaked.value != 0;
            if (!isCloaked) {
              final len = win32.GetWindowTextLength(hwnd);
              if (len > 0 && len < 512) {
                final buf = win32.wsalloc(len + 1);
                try {
                  final copied = win32.GetWindowText(hwnd, buf, len + 1);
                  if (copied > 0) {
                    final title = buf.toDartString().trim();
                    if (!isWatchdogIgnoredWindowTitle(title)) {
                      var sizeOk = minimized;
                      if (!sizeOk && win32.GetWindowRect(hwnd, rect) != 0) {
                        final w = rect.ref.right - rect.ref.left;
                        final h = rect.ref.bottom - rect.ref.top;
                        sizeOk = w >= 120 && h >= 80;
                      }
                      if (sizeOk) {
                        out.add((hwnd: hwnd, title: title));
                      }
                    }
                  }
                } finally {
                  calloc.free(buf);
                }
              }
            }
          }
        }
      }
      hwnd = win32.GetWindow(hwnd, win32.GET_WINDOW_CMD.GW_HWNDNEXT);
    }
  } catch (_) {
  } finally {
    calloc.free(cloaked);
    calloc.free(rect);
  }
  return out;
}

/// Returns visible top-level taskbar window titles on Windows in Z-order.
List<String> enumerateWindowsOpenWindowTitles() {
  final entries = _enumerateWindowsEntries(includeMinimized: true);
  final seen = <String>{};
  final titles = <String>[];
  for (final e in entries) {
    if (seen.add(e.title)) {
      titles.add(e.title);
      if (titles.length >= 24) break;
    }
  }
  return titles;
}

/// Captures a single target window on Windows into a 32x18 luma grid.
/// Uses DWM PrintWindow(PW_RENDERFULLCONTENT) first so dynamic wallpapers and
/// overlapping windows never interfere; falls back to cropping the window rect.
({bool found, Uint8List? luma}) captureWindowsSingleWindowLuma32x18(
  String targetTitle,
) {
  if (kIsWeb || !Platform.isWindows) return (found: false, luma: null);
  final match = matchWindowByTitle(
    targetTitle,
    _enumerateWindowsEntries(includeMinimized: true),
    (e) => e.title,
  );
  if (match == null) return (found: false, luma: null);
  final hwnd = match.hwnd;
  if (win32.IsIconic(hwnd) != 0) {
    // Window is still open, just minimized; skip frame evaluation.
    return (found: true, luma: null);
  }

  final rect = calloc<win32.RECT>();
  try {
    if (win32.GetWindowRect(hwnd, rect) == 0) {
      return (found: true, luma: null);
    }
    final winLeft = rect.ref.left;
    final winTop = rect.ref.top;
    final winW = rect.ref.right - winLeft;
    final winH = rect.ref.bottom - winTop;
    if (winW <= 0 || winH <= 0) return (found: true, luma: null);

    final screenDC = win32.GetDC(0);
    if (screenDC == 0) return (found: true, luma: null);
    final smallDC = win32.CreateCompatibleDC(screenDC);
    final smallBmp = win32.CreateCompatibleBitmap(
      screenDC,
      kWatchdogGridW,
      kWatchdogGridH,
    );
    if (smallDC == 0 || smallBmp == 0) {
      if (smallBmp != 0) win32.DeleteObject(smallBmp);
      if (smallDC != 0) win32.DeleteDC(smallDC);
      win32.ReleaseDC(0, screenDC);
      return (found: true, luma: null);
    }

    final oldSmall = win32.SelectObject(smallDC, smallBmp);
    final bmi = calloc<win32.BITMAPINFO>();
    final bufSize = kWatchdogGridW * kWatchdogGridH * 4;
    final pixels = calloc<Uint8>(bufSize);

    Uint8List? extractSmallLuma() {
      bmi.ref.bmiHeader.biSize = sizeOf<win32.BITMAPINFOHEADER>();
      bmi.ref.bmiHeader.biWidth = kWatchdogGridW;
      bmi.ref.bmiHeader.biHeight = -kWatchdogGridH;
      bmi.ref.bmiHeader.biPlanes = 1;
      bmi.ref.bmiHeader.biBitCount = 32;
      bmi.ref.bmiHeader.biCompression = win32.BI_COMPRESSION.BI_RGB;
      final scanlines = win32.GetDIBits(
        smallDC,
        smallBmp,
        0,
        kWatchdogGridH,
        pixels,
        bmi,
        win32.DIB_USAGE.DIB_RGB_COLORS,
      );
      if (scanlines == 0) return null;
      final out = Uint8List(kWatchdogGridW * kWatchdogGridH);
      var maxLuma = 0;
      for (var i = 0; i < out.length; i++) {
        final base = i * 4;
        final l = ((pixels[base + 2] * 77 +
                pixels[base + 1] * 150 +
                pixels[base] * 29) >>
            8);
        out[i] = l;
        if (l > maxLuma) maxLuma = l;
      }
      return maxLuma > 0 ? out : null;
    }

    try {
      win32.SetStretchBltMode(smallDC, win32.STRETCH_BLT_MODE.HALFTONE);

      // 1) Primary path: PrintWindow with PW_RENDERFULLCONTENT isolates this window alone.
      final fullDC = win32.CreateCompatibleDC(screenDC);
      final fullBmp = win32.CreateCompatibleBitmap(screenDC, winW, winH);
      if (fullDC != 0 && fullBmp != 0) {
        final oldFull = win32.SelectObject(fullDC, fullBmp);
        try {
          if (win32.PrintWindow(hwnd, fullDC, _kPwRenderFullContent) != 0) {
            final scaled = win32.StretchBlt(
              smallDC,
              0,
              0,
              kWatchdogGridW,
              kWatchdogGridH,
              fullDC,
              0,
              0,
              winW,
              winH,
              win32.ROP_CODE.SRCCOPY,
            );
            if (scaled != 0) {
              final luma = extractSmallLuma();
              if (luma != null) {
                return (found: true, luma: luma);
              }
            }
          }
        } finally {
          win32.SelectObject(fullDC, oldFull);
          win32.DeleteObject(fullBmp);
          win32.DeleteDC(fullDC);
        }
      } else {
        if (fullBmp != 0) win32.DeleteObject(fullBmp);
        if (fullDC != 0) win32.DeleteDC(fullDC);
      }

      // 2) Fallback for exclusive DX/OpenGL windows where PrintWindow returns black:
      // crop strictly to the target window's bounding box on screen.
      final screenW =
          win32.GetSystemMetrics(win32.SYSTEM_METRICS_INDEX.SM_CXSCREEN);
      final screenH =
          win32.GetSystemMetrics(win32.SYSTEM_METRICS_INDEX.SM_CYSCREEN);
      if (screenW > 0 && screenH > 0) {
        final sx = winLeft.clamp(0, screenW - 1);
        final sy = winTop.clamp(0, screenH - 1);
        final sw = (rect.ref.right.clamp(0, screenW) - sx).clamp(1, screenW - sx);
        final sh = (rect.ref.bottom.clamp(0, screenH) - sy).clamp(1, screenH - sy);
        if (win32.StretchBlt(
              smallDC,
              0,
              0,
              kWatchdogGridW,
              kWatchdogGridH,
              screenDC,
              sx,
              sy,
              sw,
              sh,
              win32.ROP_CODE.SRCCOPY,
            ) !=
            0) {
          return (found: true, luma: extractSmallLuma());
        }
      }
      return (found: true, luma: null);
    } catch (_) {
      return (found: true, luma: null);
    } finally {
      calloc.free(pixels);
      calloc.free(bmi);
      win32.SelectObject(smallDC, oldSmall);
      win32.DeleteObject(smallBmp);
      win32.DeleteDC(smallDC);
      win32.ReleaseDC(0, screenDC);
    }
  } finally {
    calloc.free(rect);
  }
}

/// Checks whether a Windows process image name is currently running.
Future<bool> isWindowsProcessRunning(String rawName) async {
  if (kIsWeb || !Platform.isWindows) return false;
  final proc = sanitizeProcessName(rawName);
  if (proc.isEmpty) return false;
  try {
    final res = await Process.run(
      'tasklist',
      ['/FI', 'IMAGENAME eq $proc', '/FO', 'CSV', '/NH'],
      runInShell: false,
    ).timeout(const Duration(seconds: 3));
    final out = res.stdout.toString().toLowerCase();
    return out.contains('"${proc.toLowerCase()}"');
  } catch (_) {
    return false;
  }
}

/// Cross-device Watchdog engine:
/// - Both PC & Android poll account alerts every 5s and trigger native OS notifications.
/// - Windows host evaluates active watchdog rules targeting itself every 3s even after disconnect.
class ScreenWatchdogService {
  ScreenWatchdogService._();
  static final ScreenWatchdogService instance = ScreenWatchdogService._();

  final RxList<WatchdogTaskItem> activeTasks = <WatchdogTaskItem>[].obs;
  final RxList<WatchdogAlertItem> recentAlerts = <WatchdogAlertItem>[].obs;
  final RxInt unreadAlertCount = 0.obs;

  String _token = '';
  String _myDeviceId = '';
  String _myDeviceName = '';
  int _lastAlertId = -1;
  bool _alertPolling = false;
  bool _hostEvaluating = false;
  int _pollTickCount = 0;
  String _lastReportedWindowsSig = '';

  Timer? _syncTimer;
  Timer? _hostTimer;
  final Map<String, WatchdogTaskEvaluator> _evaluators = {};

  void syncAuth({
    required String token,
    required String deviceId,
    required String deviceName,
  }) {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) {
      stop();
      return;
    }
    final changed = cleanToken != _token || deviceId.trim() != _myDeviceId;
    _token = cleanToken;
    _myDeviceId = deviceId.trim();
    _myDeviceName = deviceName.trim().isNotEmpty
        ? deviceName.trim()
        : RemotePlayDirectoryClient.currentHostname();
    if (changed) {
      _lastAlertId = -1;
    }
    if (_syncTimer == null) {
      _syncTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        unawaited(_pollTick());
      });
      unawaited(_pollTick());
    }
    if (!kIsWeb && Platform.isWindows && _hostTimer == null) {
      _hostTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        unawaited(_evaluateHostTasks());
      });
    }
  }

  void stop() {
    AndroidKeepAlive.instance.clearAll();
    _syncTimer?.cancel();
    _syncTimer = null;
    _hostTimer?.cancel();
    _hostTimer = null;
    _token = '';
    _myDeviceId = '';
    _lastAlertId = -1;
    _pollTickCount = 0;
    _lastReportedWindowsSig = '';
    _evaluators.clear();
    activeTasks.clear();
  }

  void markAlertsRead() {
    unreadAlertCount.value = 0;
  }

  Future<List<String>> fetchDeviceWindows(String deviceId) async {
    final targetId = deviceId.trim();
    if (targetId.isEmpty) return const [];
    if (!kIsWeb && Platform.isWindows && targetId == _myDeviceId) {
      return enumerateWindowsOpenWindowTitles();
    }
    if (_token.isEmpty) return const [];
    final list = await RemotePlayDirectoryClient.listWatchdogWindows(
      token: _token,
      deviceId: targetId,
    );
    return list ?? const [];
  }

  Future<bool> createTask({
    required String deviceId,
    required String deviceName,
    required String mode,
    WatchdogRegion region = const WatchdogRegion(),
    String windowTitle = '',
    int idleSeconds = 180,
    String processName = '',
    String note = '',
  }) async {
    if (_token.isEmpty) return false;
    await NativeNotifier.requestPermissionIfNeeded();
    final updated = await RemotePlayDirectoryClient.upsertWatchdogTask(
      token: _token,
      deviceId: deviceId,
      deviceName: deviceName,
      mode: mode,
      region: region,
      windowTitle: windowTitle,
      idleSeconds: idleSeconds,
      processName: processName,
      note: note,
      active: true,
    );
    if (updated == null) return false;
    activeTasks.assignAll(updated);
    _reconcileHostEvaluators();
    _syncAndroidWatchdogPoller();
    return true;
  }

  Future<bool> cancelTask(String taskId) async {
    if (_token.isEmpty) return false;
    final updated = await RemotePlayDirectoryClient.upsertWatchdogTask(
      token: _token,
      taskId: taskId,
      deviceId: '',
      active: false,
    );
    if (updated == null) return false;
    activeTasks.assignAll(updated);
    _reconcileHostEvaluators();
    _syncAndroidWatchdogPoller();
    return true;
  }

  Future<bool> sendTestAlert({
    required String deviceId,
    required String deviceName,
  }) async {
    if (_token.isEmpty) return false;
    await NativeNotifier.requestPermissionIfNeeded();
    final pushed = await RemotePlayDirectoryClient.pushWatchdogAlert(
      token: _token,
      deviceId: deviceId,
      deviceName: deviceName,
      mode: 'test',
      title: 'ZeroFrame 盯屏通知测试成功',
      body: '设备 $deviceName 与当前账号的 PC / 手机系统通知已打通！',
    );
    if (pushed != null) {
      unawaited(_pollTick());
      return true;
    }
    return false;
  }

  Future<void> refreshTasks() async {
    if (_token.isEmpty) return;
    final tasks = await RemotePlayDirectoryClient.listWatchdogTasks(
      token: _token,
    );
    if (tasks != null) {
      activeTasks.assignAll(tasks);
      _reconcileHostEvaluators();
    }
  }

  Future<void> _pollTick() async {
    if (_token.isEmpty || _alertPolling) return;
    _alertPolling = true;
    try {
      final results = await Future.wait([
        RemotePlayDirectoryClient.pollWatchdogAlerts(
          token: _token,
          sinceId: _lastAlertId,
        ),
        RemotePlayDirectoryClient.listWatchdogTasks(token: _token),
      ]);
      final alertRes = results[0] as WatchdogAlertsPollResult?;
      final tasksRes = results[1] as List<WatchdogTaskItem>?;

      if (tasksRes != null) {
        activeTasks.assignAll(tasksRes);
        _reconcileHostEvaluators();
      }
      if (alertRes != null) {
        final nativeAlertId =
            await AndroidKeepAlive.instance.getLastNativeAlertId();
        final wasInit = _lastAlertId < 0;
        if (alertRes.latestId > _lastAlertId) {
          _lastAlertId = alertRes.latestId;
        }
        if (!wasInit && alertRes.alerts.isNotEmpty) {
          for (final alert in alertRes.alerts) {
            recentAlerts.insert(0, alert);
            if (recentAlerts.length > 30) {
              recentAlerts.removeLast();
            }
            unreadAlertCount.value++;
            // Skip duplicate OS notification if native Kotlin KeepAliveService already posted it in background.
            if (alert.id <= nativeAlertId) {
              continue;
            }
            unawaited(
              NativeNotifier.show(
                title: alert.title,
                body: alert.body,
                onTap: alert.deviceId.isNotEmpty &&
                        alert.deviceId != _myDeviceId
                    ? () {
                        final ctx = Get.context;
                        if (ctx != null) connect(ctx, alert.deviceId);
                      }
                    : null,
              ),
            );
          }
        }
      }
      _syncAndroidWatchdogPoller();
      _pollTickCount++;
      if (!kIsWeb &&
          Platform.isWindows &&
          _myDeviceId.isNotEmpty &&
          (_pollTickCount == 1 || _pollTickCount % 2 == 0)) {
        final titles = enumerateWindowsOpenWindowTitles();
        final sig = titles.join('\n');
        if (sig != _lastReportedWindowsSig || _pollTickCount % 6 == 0) {
          _lastReportedWindowsSig = sig;
          unawaited(
            RemotePlayDirectoryClient.reportWatchdogWindows(
              token: _token,
              deviceId: _myDeviceId,
              titles: titles,
            ),
          );
        }
      }
    } catch (_) {
    } finally {
      _alertPolling = false;
    }
  }

  void _syncAndroidWatchdogPoller() {
    if (kIsWeb || !Platform.isAndroid) return;
    AndroidKeepAlive.instance.updateWatchdogState(
      hasActiveWatchdog: activeTasks.isNotEmpty,
      token: _token,
      baseUrl: RemotePlayDirectoryClient.activeBaseUrl,
      sinceId: _lastAlertId,
    );
  }

  void _reconcileHostEvaluators() {
    if (kIsWeb || !Platform.isWindows || _myDeviceId.isEmpty) return;
    final mine = activeTasks
        .where((t) => t.active && t.deviceId == _myDeviceId)
        .toList();
    final keepIds = mine.map((t) => t.taskId).toSet();
    _evaluators.removeWhere((id, _) => !keepIds.contains(id));
    final now = DateTime.now();
    for (final task in mine) {
      _evaluators.putIfAbsent(
        task.taskId,
        () => WatchdogTaskEvaluator(task, now),
      );
    }
  }

  Future<void> _evaluateHostTasks() async {
    if (_hostEvaluating || _evaluators.isEmpty || _token.isEmpty) return;
    _hostEvaluating = true;
    try {
      final now = DateTime.now();
      final entries = _evaluators.entries.toList();
      for (final entry in entries) {
        final task = entry.value.task;
        String? reason;
        if (task.mode == 'process_exit') {
          final running = await isWindowsProcessRunning(task.processName);
          reason = entry.value.evaluateProcessRunning(running);
        } else if (task.windowTitle.isNotEmpty) {
          final cap = captureWindowsSingleWindowLuma32x18(task.windowTitle);
          if (!cap.found) {
            reason = entry.value.evaluateWindowMissing();
          } else if (cap.luma != null) {
            reason = entry.value.evaluateFrame(cap.luma!, now);
          }
        } else {
          final sample = captureWindowsRegionLuma32x18(task.region);
          if (sample != null) {
            reason = entry.value.evaluateFrame(sample, now);
          }
        }
        if (reason != null) {
          _evaluators.remove(entry.key);
          final hostName =
              task.deviceName.isNotEmpty ? task.deviceName : _myDeviceName;
          final title = task.mode == 'process_exit'
              ? '$hostName · 进程已结束'
              : reason.contains('已关闭或消失')
                  ? '$hostName · 目标窗口已关闭'
                  : task.mode == 'screen_change'
                      ? '$hostName · 画面发生变化'
                      : '$hostName · 任务疑似已完成/静止';
          await RemotePlayDirectoryClient.pushWatchdogAlert(
            token: _token,
            taskId: task.taskId,
            deviceId: _myDeviceId,
            deviceName: hostName,
            mode: task.mode,
            title: title,
            body: reason,
          );
          unawaited(_pollTick());
        }
      }
    } catch (_) {
    } finally {
      _hostEvaluating = false;
    }
  }
}
