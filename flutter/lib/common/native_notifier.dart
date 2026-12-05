import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

/// Dispatches native OS system notifications directly to Windows PC and Android phone
/// without any email or external push service setup.
class NativeNotifier {
  static const MethodChannel _androidChannel = MethodChannel('mChannel');

  static String escapeXml(String input) {
    return input
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  static String buildWindowsToastScript({
    required String title,
    required String body,
  }) {
    final safeTitle = escapeXml(title);
    final safeBody = escapeXml(body);
    return '''
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
\$xml = New-Object Windows.Data.Xml.Dom.XmlDocument
\$xml.LoadXml('<toast duration="short"><visual><binding template="ToastGeneric"><text>$safeTitle</text><text>$safeBody</text></binding></visual></toast>')
\$toast = [Windows.UI.Notifications.ToastNotification]::new(\$xml)
\$appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WindowsPowerShell\\v1.0\\powershell.exe'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier(\$appId).Show(\$toast)
''';
  }

  static String _encodeUtf16LeBase64(String script) {
    final units = script.codeUnits;
    final bytes = Uint8List(units.length * 2);
    for (var i = 0; i < units.length; i++) {
      bytes[i * 2] = units[i] & 0xFF;
      bytes[i * 2 + 1] = (units[i] >> 8) & 0xFF;
    }
    return base64Encode(bytes);
  }

  static Future<void> requestPermissionIfNeeded() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _androidChannel.invokeMethod('request_notification_permission');
    } catch (_) {}
  }

  static Future<void> show({
    required String title,
    required String body,
    VoidCallback? onTap,
  }) async {
    // 1. OS-level system notification (works even when app is minimized or in background).
    if (!kIsWeb && Platform.isAndroid) {
      try {
        await _androidChannel.invokeMethod('show_local_notification', {
          'title': title,
          'body': body,
        });
      } catch (_) {}
    } else if (!kIsWeb && Platform.isWindows) {
      try {
        final encoded = _encodeUtf16LeBase64(
          buildWindowsToastScript(title: title, body: body),
        );
        await Process.start(
          'powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-WindowStyle',
            'Hidden',
            '-EncodedCommand',
            encoded,
          ],
          mode: ProcessStartMode.detached,
          runInShell: false,
        );
      } catch (_) {}
    }

    // 2. Interactive in-app snackbar so foreground users can act immediately.
    try {
      if (Get.overlayContext != null) {
        Get.snackbar(
          title,
          body,
          snackPosition: SnackPosition.TOP,
          duration: const Duration(seconds: 6),
          backgroundColor: const Color(0xF51D2621),
          colorText: Colors.white,
          borderColor: const Color(0x99D8EB87),
          borderWidth: 1.1,
          margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          icon: const Icon(
            Icons.notifications_active_rounded,
            color: Color(0xFFD8EB87),
          ),
          mainButton: onTap != null
              ? TextButton(
                  onPressed: () {
                    Get.closeCurrentSnackbar();
                    onTap();
                  },
                  child: const Text(
                    '立即连接',
                    style: TextStyle(
                      color: Color(0xFFD8EB87),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                )
              : null,
        );
      }
    } catch (_) {}
  }
}
