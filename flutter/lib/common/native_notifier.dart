import 'dart:convert';
import 'dart:io';

import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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

    // 2. Interactive in-app banner so foreground users can act immediately.
    try {
      BotToast.showCustomNotification(
        duration: const Duration(seconds: 7),
        toastBuilder: (cancel) => Material(
          color: Colors.transparent,
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            constraints: const BoxConstraints(maxWidth: 440),
            decoration: BoxDecoration(
              color: const Color(0xF51D2621),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0x99D8EB87), width: 1.1),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black54,
                  blurRadius: 18,
                  offset: Offset(0, 6),
                ),
              ],
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.notifications_active_rounded,
                  color: Color(0xFFD8EB87),
                  size: 22,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        body,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                if (onTap != null) ...[
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () {
                      cancel();
                      onTap();
                    },
                    style: TextButton.styleFrom(
                      backgroundColor: const Color(0xFFD8EB87),
                      foregroundColor: const Color(0xFF141B17),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text(
                      '立即连接',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    } catch (_) {}
  }
}
