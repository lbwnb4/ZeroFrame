import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Coordinates Android foreground KeepAliveService so HyperOS / MIUI / Android
/// does not freeze active remote sessions or background Watchdog alert polling.
class AndroidKeepAlive {
  AndroidKeepAlive._();
  static final AndroidKeepAlive instance = AndroidKeepAlive._();

  static const MethodChannel _channel = MethodChannel('mChannel');

  bool _loggedIn = false;
  int _activeSessions = 0;

  void setLoggedIn(bool loggedIn) {
    if (_loggedIn == loggedIn) return;
    _loggedIn = loggedIn;
    _apply();
  }

  void enterRemoteSession() {
    _activeSessions++;
    _apply();
  }

  void leaveRemoteSession() {
    if (_activeSessions > 0) {
      _activeSessions--;
    }
    _apply();
  }

  Future<bool> isIgnoringBatteryOptimizations() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      final res =
          await _channel.invokeMethod<bool>('is_ignoring_battery_optimizations');
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> requestIgnoreBatteryOptimizations() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('request_ignore_battery_optimizations');
    } catch (_) {}
  }

  Future<void> _apply() async {
    if (kIsWeb || !Platform.isAndroid) return;
    final inSession = _activeSessions > 0;
    final enabled = inSession || _loggedIn;
    final text = inSession
        ? '正在保持远程桌面连接，切后台不断连'
        : '后台运行中 · 智能盯屏与设备通知已就绪';
    try {
      await _channel.invokeMethod('set_keep_alive', {
        'enabled': enabled,
        'in_session': inSession,
        'text': text,
      });
    } catch (_) {}
  }
}
