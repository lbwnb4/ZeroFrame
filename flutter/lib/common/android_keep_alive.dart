import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Coordinates Android on-demand KeepAliveService:
/// - Runs ONLY during an active remote session or when Watchdog tasks are active (never when idle).
/// - Uses IMPORTANCE_MIN + VISIBILITY_SECRET so it never clutters the lockscreen.
/// - Delegates background Watchdog alert polling to a native Kotlin thread so alerts
///   fire immediately even on the phone Home screen or while screen-locked.
class AndroidKeepAlive {
  AndroidKeepAlive._();
  static final AndroidKeepAlive instance = AndroidKeepAlive._();

  static const MethodChannel _channel = MethodChannel('mChannel');

  int _activeSessions = 0;
  bool _hasActiveWatchdog = false;
  String _token = '';
  String _baseUrl = '';
  int _sinceId = -1;

  void updateWatchdogState({
    required bool hasActiveWatchdog,
    required String token,
    required String baseUrl,
    required int sinceId,
  }) {
    final changed = hasActiveWatchdog != _hasActiveWatchdog ||
        token != _token ||
        baseUrl != _baseUrl ||
        sinceId > _sinceId;
    _hasActiveWatchdog = hasActiveWatchdog;
    _token = token;
    _baseUrl = baseUrl;
    if (sinceId > _sinceId) {
      _sinceId = sinceId;
    }
    if (changed) {
      _apply();
    }
  }

  void clearAll() {
    _hasActiveWatchdog = false;
    _token = '';
    _sinceId = -1;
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

  Future<int> getLastNativeAlertId() async {
    if (kIsWeb || !Platform.isAndroid) return -1;
    try {
      final res = await _channel.invokeMethod<int>('get_last_native_alert_id');
      return res ?? -1;
    } catch (_) {
      return -1;
    }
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
    // Foreground keep-alive service disabled to avoid excessive heat/battery drain.
    try {
      await _channel.invokeMethod('set_keep_alive', {
        'enabled': false,
        'in_session': false,
        'has_watchdog': false,
        'text': '',
        'token': '',
        'base_url': '',
        'since_id': -1,
      });
    } catch (_) {}
  }
}
