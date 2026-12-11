import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/peer_model.dart';

class DirectoryLoginResult {
  const DirectoryLoginResult({
    required this.ok,
    required this.reachable,
    this.token = '',
    this.error = '',
    this.devices = const [],
  });

  final bool ok;
  final bool reachable;
  final String token;
  final String error;
  final List<Peer> devices;
}

class RelayAcquireResult {
  const RelayAcquireResult({
    required this.reachable,
    this.granted = false,
    this.queued = false,
    this.leaseId = '',
    this.ticketId = '',
    this.position = 0,
    this.ahead = 0,
    this.queueLength = 0,
    this.activeCount = 0,
    this.maxConcurrent = 15,
    this.maxMbps = 10,
    this.idleTimeoutSec = 1800,
    this.estWaitSec = 30,
    this.isVip = false,
  });

  final bool reachable;
  final bool granted;
  final bool queued;
  final String leaseId;
  final String ticketId;
  final int position;
  final int ahead;
  final int queueLength;
  final int activeCount;
  final int maxConcurrent;
  final int maxMbps;
  final int idleTimeoutSec;
  final int estWaitSec;
  final bool isVip;
}

class RelayHeartbeatResult {
  const RelayHeartbeatResult({
    required this.revoked,
    this.reason = '',
    this.message = '',
  });

  final bool revoked;
  final String reason;
  final String message;
}

class WatchdogRegion {
  const WatchdogRegion({
    this.x = 0,
    this.y = 0,
    this.w = 1,
    this.h = 1,
  });

  final double x;
  final double y;
  final double w;
  final double h;

  Map<String, dynamic> toJson() => {'x': x, 'y': y, 'w': w, 'h': h};

  factory WatchdogRegion.fromJson(dynamic raw) {
    if (raw is! Map) return const WatchdogRegion();
    return WatchdogRegion(
      x: (raw['x'] as num?)?.toDouble() ?? 0,
      y: (raw['y'] as num?)?.toDouble() ?? 0,
      w: (raw['w'] as num?)?.toDouble() ?? 1,
      h: (raw['h'] as num?)?.toDouble() ?? 1,
    );
  }
}

class WatchdogTaskItem {
  const WatchdogTaskItem({
    required this.taskId,
    required this.deviceId,
    required this.deviceName,
    required this.mode,
    required this.region,
    this.windowTitle = '',
    this.sensitivity = 'high',
    this.learnBackground = false,
    required this.idleSeconds,
    required this.processName,
    required this.note,
    required this.active,
    required this.createdAt,
  });

  final String taskId;
  final String deviceId;
  final String deviceName;
  final String mode;
  final WatchdogRegion region;
  final String windowTitle;
  final String sensitivity;
  final bool learnBackground;
  final int idleSeconds;
  final String processName;
  final String note;
  final bool active;
  final int createdAt;

  factory WatchdogTaskItem.fromJson(Map<dynamic, dynamic> raw) {
    return WatchdogTaskItem(
      taskId: (raw['task_id'] ?? '').toString(),
      deviceId: (raw['device_id'] ?? '').toString(),
      deviceName: (raw['device_name'] ?? '').toString(),
      mode: (raw['mode'] ?? '').toString(),
      region: WatchdogRegion.fromJson(raw['region']),
      windowTitle: (raw['window_title'] ?? '').toString(),
      sensitivity: (raw['sensitivity'] ?? 'standard').toString(),
      learnBackground: raw['learn_bg'] == true,
      idleSeconds: (raw['idle_seconds'] as num?)?.toInt() ?? 120,
      processName: (raw['process_name'] ?? '').toString(),
      note: (raw['note'] ?? '').toString(),
      active: raw['active'] == true,
      createdAt: (raw['created_at'] as num?)?.toInt() ?? 0,
    );
  }
}

class WatchdogAlertItem {
  const WatchdogAlertItem({
    required this.id,
    required this.taskId,
    required this.deviceId,
    required this.deviceName,
    required this.mode,
    required this.title,
    required this.body,
    required this.createdAt,
  });

  final int id;
  final String taskId;
  final String deviceId;
  final String deviceName;
  final String mode;
  final String title;
  final String body;
  final int createdAt;

  factory WatchdogAlertItem.fromJson(Map<dynamic, dynamic> raw) {
    return WatchdogAlertItem(
      id: (raw['id'] as num?)?.toInt() ?? 0,
      taskId: (raw['task_id'] ?? '').toString(),
      deviceId: (raw['device_id'] ?? '').toString(),
      deviceName: (raw['device_name'] ?? '').toString(),
      mode: (raw['mode'] ?? '').toString(),
      title: (raw['title'] ?? '').toString(),
      body: (raw['body'] ?? '').toString(),
      createdAt: (raw['created_at'] as num?)?.toInt() ?? 0,
    );
  }
}

class WatchdogAlertsPollResult {
  const WatchdogAlertsPollResult({
    required this.latestId,
    required this.alerts,
  });

  final int latestId;
  final List<WatchdogAlertItem> alerts;
}

class RemotePlayDirectoryClient {
  static const Duration _timeout = Duration(seconds: 5);

  static const String _primaryBaseUrl = String.fromEnvironment(
    'ZEROFRAME_DIRECTORY_API',
    defaultValue: 'http://your-server.example.com:21114',
  );
  static const List<String> _baseUrls = [
    _primaryBaseUrl,
    kBuiltinDirectoryServer,
  ];
  static String _activeBaseUrl = _baseUrls.first;
  static String get activeBaseUrl => _activeBaseUrl;

  static List<String> _candidateUrls() => [
        _activeBaseUrl,
        for (final u in _baseUrls)
          if (u != _activeBaseUrl) u,
      ];

  static Future<List<InternetAddress>> _physicalIpv4Addresses() async {
    try {
      final addresses = <InternetAddress>{};
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
        includeLoopback: false,
      );
      final skipName = RegExp(
        r'loopback|vethernet|wsl|meta|clash|mihomo|tun|tap|tailscale|zerotier|wireguard|openvpn|vmware|virtualbox',
        caseSensitive: false,
      );
      for (final nic in interfaces) {
        if (skipName.hasMatch(nic.name)) continue;
        for (final addr in nic.addresses) {
          final ip = addr.address;
          if (ip.startsWith('127.') ||
              ip.startsWith('169.254.') ||
              ip.startsWith('198.18.') ||
              ip.startsWith('198.19.')) continue;
          addresses.add(addr);
        }
      }
      return addresses.toList();
    } on SocketException {
      return const [];
    }
  }

  static ConnectionTask<Socket> _connectPhysical(
    Uri destination,
    List<InternetAddress> addresses,
    Duration timeout,
  ) {
    final result = Completer<Socket>();
    final pending = <ConnectionTask<Socket>>{};
    var remaining = addresses.length;
    var cancelled = false;
    final port = destination.hasPort
        ? destination.port
        : (destination.scheme == 'https' ? 443 : 80);
    for (final address in addresses) {
      unawaited(() async {
        ConnectionTask<Socket>? task;
        try {
          task = await Socket.startConnect(destination.host, port,
              sourceAddress: address);
          if (cancelled || result.isCompleted) {
            task.cancel();
            return;
          }
          pending.add(task);
          final socket = await task.socket.timeout(timeout, onTimeout: () {
            task!.cancel();
            throw TimeoutException('Physical network connection timed out');
          });
          if (cancelled || result.isCompleted) {
            socket.destroy();
          } else {
            pending.remove(task);
            result.complete(socket);
            for (final other in pending) {
              other.cancel();
            }
          }
        } catch (_) {
          remaining--;
          if (!result.isCompleted && remaining == 0) {
            result.completeError(const SocketException(
                'No physical network could reach the account server'));
          }
        } finally {
          pending.remove(task);
        }
      }());
    }
    return ConnectionTask.fromSocket(result.future, () {
      cancelled = true;
      for (final task in pending) {
        task.cancel();
      }
      if (!result.isCompleted) {
        result.completeError(
            const SocketException('Account connection cancelled'));
      }
    });
  }

  static Future<({int statusCode, String body})> _postJson(
    String url,
    Map<String, dynamic> payload, {
    String? bearerToken,
    Duration timeout = _timeout,
  }) async {
    final uri = Uri.parse(url);
    final addresses =
        !kIsWeb && Platform.isWindows ? await _physicalIpv4Addresses() : null;
    if (addresses != null && addresses.isEmpty) {
      throw const SocketException('No physical IPv4 network available');
    }
    final client = HttpClient()..connectionTimeout = timeout;
    client.findProxy = (_) => 'DIRECT';
    if (addresses != null) {
      client.connectionFactory = (targetUri, _, __) async =>
          _connectPhysical(targetUri, addresses, timeout);
    }
    try {
      final req = await client.postUrl(uri).timeout(timeout);
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      if (bearerToken != null && bearerToken.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
      }
      req.add(utf8.encode(jsonEncode(payload)));
      final resp = await req.close().timeout(timeout);
      final body = await resp.transform(utf8.decoder).join().timeout(timeout);
      return (statusCode: resp.statusCode, body: body);
    } finally {
      client.close(force: true);
    }
  }

  static Future<({int statusCode, String body})> _getJson(
    String url, {
    String? bearerToken,
    Duration timeout = _timeout,
  }) async {
    final uri = Uri.parse(url);
    final addresses =
        !kIsWeb && Platform.isWindows ? await _physicalIpv4Addresses() : null;
    if (addresses != null && addresses.isEmpty) {
      throw const SocketException('No physical IPv4 network available');
    }
    final client = HttpClient()..connectionTimeout = timeout;
    client.findProxy = (_) => 'DIRECT';
    if (addresses != null) {
      client.connectionFactory = (targetUri, _, __) async =>
          _connectPhysical(targetUri, addresses, timeout);
    }
    try {
      final req = await client.getUrl(uri).timeout(timeout);
      if (bearerToken != null && bearerToken.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
      }
      final resp = await req.close().timeout(timeout);
      final body = await resp.transform(utf8.decoder).join().timeout(timeout);
      return (statusCode: resp.statusCode, body: body);
    } finally {
      client.close(force: true);
    }
  }

  static String currentPlatformLabel() {
    if (kIsWeb) return 'WebDesktop';
    if (Platform.isAndroid) return kPeerPlatformAndroid;
    if (Platform.isIOS) return kPeerPlatformIOS;
    if (Platform.isWindows) return kPeerPlatformWindows;
    if (Platform.isMacOS) return kPeerPlatformMacOS;
    if (Platform.isLinux) return kPeerPlatformLinux;
    return Platform.operatingSystem;
  }

  static String currentHostname() {
    try {
      return Platform.localHostname;
    } catch (_) {
      return '';
    }
  }

  static List<Peer> parseDevices(dynamic rawList) {
    if (rawList is! List) return const [];
    final out = <Peer>[];
    for (final item in rawList) {
      if (item is! Map) continue;
      final id = (item['id'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      final peer = Peer.fromJson({
        'id': id,
        'hostname': (item['hostname'] ?? '').toString(),
        'username': '',
        'platform': (item['platform'] ?? '').toString(),
        'alias': '',
      });
      peer.online = item['online'] == true;
      out.add(peer);
    }
    return out;
  }

  static Future<DirectoryLoginResult> _authRequest({
    required String path,
    required String account,
    required String password,
    required String deviceId,
    required String fallbackError,
  }) async {
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base$path',
          {
            'account': account.trim(),
            'password': password.trim(),
            'device_id': deviceId.trim(),
            'hostname': currentHostname(),
            'platform': currentPlatformLabel(),
          },
        );
        dynamic body;
        try {
          body = jsonDecode(resp.body);
        } catch (_) {}
        if (resp.statusCode == 404 && (body is! Map || body['error'] == null)) {
          continue;
        }
        if (resp.statusCode == 200 && body is Map && body['ok'] == true) {
          _activeBaseUrl = base;
          return DirectoryLoginResult(
            ok: true,
            reachable: true,
            token: (body['token'] ?? '').toString(),
            devices: parseDevices(body['devices']),
          );
        }
        final err =
            (body is Map ? (body['error'] ?? '') : '').toString().trim();
        return DirectoryLoginResult(
          ok: false,
          reachable: true,
          error: err.isEmpty ? '$fallbackError（HTTP ${resp.statusCode}）' : err,
        );
      } catch (_) {}
    }
    return const DirectoryLoginResult(ok: false, reachable: false);
  }

  static Future<DirectoryLoginResult> register({
    required String account,
    required String password,
    required String deviceId,
  }) =>
      _authRequest(
        path: '/api/rp/register',
        account: account,
        password: password,
        deviceId: deviceId,
        fallbackError: '注册失败',
      );

  static Future<DirectoryLoginResult> login({
    required String account,
    required String password,
    required String deviceId,
  }) =>
      _authRequest(
        path: '/api/rp/login',
        account: account,
        password: password,
        deviceId: deviceId,
        fallbackError: '登录失败',
      );

  static Future<List<Peer>?> heartbeat({
    required String token,
    required String deviceId,
  }) async {
    if (token.trim().isEmpty) return null;
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base/api/rp/heartbeat',
          {
            'device_id': deviceId.trim(),
            'hostname': currentHostname(),
            'platform': currentPlatformLabel(),
          },
          bearerToken: token.trim(),
        );
        if (resp.statusCode == 404) continue;
        if (resp.statusCode != 200) return null;
        final body = jsonDecode(resp.body);
        if (body is Map && body['ok'] == true) {
          _activeBaseUrl = base;
          return parseDevices(body['devices']);
        }
      } catch (_) {}
    }
    return null;
  }

  static Future<void> logout({
    required String token,
    required String deviceId,
  }) async {
    if (token.trim().isEmpty) return;
    try {
      await _postJson(
        '$_activeBaseUrl/api/rp/logout',
        {'device_id': deviceId.trim()},
        bearerToken: token.trim(),
        timeout: const Duration(seconds: 2),
      );
    } catch (_) {}
  }

  static Future<({bool ok, String error})> sendPowerCommand({
    required String token,
    required String deviceId,
    required String action,
    String myDeviceId = '',
  }) async {
    final trimmedToken = token.trim();
    final trimmedTarget = deviceId.trim();
    final normalizedAction = action.trim().toLowerCase();
    if (trimmedToken.isEmpty) {
      return (ok: false, error: '登录状态已失效，请重新登录');
    }
    if (trimmedTarget.isEmpty) {
      return (ok: false, error: '目标设备 ID 不能为空');
    }
    if (normalizedAction != 'restart' && normalizedAction != 'shutdown') {
      return (ok: false, error: '不支持的电源操作类型');
    }
    String? lastError;
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base/api/rp/device/power',
          {
            'device_id': trimmedTarget,
            'action': normalizedAction,
            'my_device_id': myDeviceId.trim(),
          },
          bearerToken: trimmedToken,
          timeout: const Duration(seconds: 5),
        );
        if (resp.statusCode == 404 && resp.body.trim().isEmpty) continue;
        final body = jsonDecode(resp.body);
        if (body is Map) {
          if (resp.statusCode == 200 && body['ok'] == true) {
            _activeBaseUrl = base;
            return (ok: true, error: '');
          }
          final errMsg = (body['error'] ?? '').toString().trim();
          if (errMsg.isNotEmpty) {
            return (ok: false, error: errMsg);
          }
        }
        lastError = '服务端返回异常 (${resp.statusCode})';
      } catch (_) {
        lastError = '无法连接账号服务，请检查网络';
      }
    }
    return (ok: false, error: lastError ?? '发送电源指令失败');
  }

  static Future<List<Peer>?> deleteDevice({
    required String token,
    required String deviceId,
    required String myDeviceId,
  }) async {
    final trimmedToken = token.trim();
    final trimmedTarget = deviceId.trim();
    if (trimmedToken.isEmpty || trimmedTarget.isEmpty) return null;
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base/api/rp/device/delete',
          {
            'device_id': trimmedTarget,
            'my_device_id': myDeviceId.trim(),
          },
          bearerToken: trimmedToken,
          timeout: const Duration(seconds: 4),
        );
        final body = jsonDecode(resp.body);
        if (body is Map && body['ok'] == true) {
          _activeBaseUrl = base;
          return parseDevices(body['devices']);
        }
      } catch (_) {}
    }
    return null;
  }

  static Future<void> syncConfig({
    required String token,
    required String deviceId,
    required String accessMode,
    required int defaultFps,
    required String defaultCodec,
  }) async {
    final trimmedToken = token.trim();
    final trimmedId = deviceId.trim();
    if (trimmedToken.isEmpty || trimmedId.isEmpty) return;
    try {
      await _postJson(
        '$_activeBaseUrl/api/rp/config',
        {
          'device_id': trimmedId,
          'access_mode': accessMode,
          'default_fps': defaultFps,
          'default_codec': defaultCodec,
        },
        bearerToken: trimmedToken,
        timeout: const Duration(seconds: 3),
      );
    } catch (_) {}
  }

  static Future<void> reportSession({
    required String token,
    required String controllerId,
    required String controlledId,
    required String connType,
    String event = 'start',
  }) async {
    final trimmedToken = token.trim();
    final c1 = controllerId.trim();
    final c2 = controlledId.trim();
    if (trimmedToken.isEmpty || c1.isEmpty || c2.isEmpty) return;
    try {
      await _postJson(
        '$_activeBaseUrl/api/rp/session',
        {
          'controller_id': c1,
          'controlled_id': c2,
          'conn_type': connType,
          'event': event,
        },
        bearerToken: trimmedToken,
        timeout: const Duration(seconds: 3),
      );
    } catch (_) {}
  }

  static Future<RelayAcquireResult> acquireRelaySlot({
    String token = '',
    String ticketId = '',
    required String controllerId,
    required String controlledId,
  }) async {
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base/api/rp/relay/acquire',
          {
            'ticket_id': ticketId.trim(),
            'controller_id': controllerId.trim(),
            'controlled_id': controlledId.trim(),
            'hostname': currentHostname(),
            'platform': currentPlatformLabel(),
          },
          bearerToken: token.trim().isEmpty ? null : token.trim(),
          timeout: const Duration(seconds: 4),
        );
        if (resp.statusCode != 200) continue;
        final body = jsonDecode(resp.body);
        if (body is! Map || body['ok'] != true) continue;
        _activeBaseUrl = base;
        final status = (body['status'] ?? '').toString();
        return RelayAcquireResult(
          reachable: true,
          granted: status == 'granted',
          queued: status == 'queued',
          leaseId: (body['lease_id'] ?? '').toString(),
          ticketId: (body['ticket_id'] ?? '').toString(),
          position: (body['position'] as num?)?.toInt() ?? 0,
          ahead: (body['ahead'] as num?)?.toInt() ?? 0,
          queueLength: (body['queue_length'] as num?)?.toInt() ?? 0,
          activeCount: (body['active_count'] as num?)?.toInt() ?? 0,
          maxConcurrent: (body['max_concurrent'] as num?)?.toInt() ?? 15,
          maxMbps: (body['max_mbps'] as num?)?.toInt() ?? 10,
          idleTimeoutSec: (body['idle_timeout_sec'] as num?)?.toInt() ?? 1800,
          estWaitSec: (body['est_wait_sec'] as num?)?.toInt() ?? 30,
          isVip: body['is_vip'] == true,
        );
      } catch (_) {}
    }
    return const RelayAcquireResult(reachable: false);
  }

  static Future<RelayHeartbeatResult?> heartbeatRelaySlot({
    required String leaseId,
    required int idleSec,
    required bool active,
  }) async {
    if (leaseId.trim().isEmpty) return null;
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base/api/rp/relay/heartbeat',
          {
            'lease_id': leaseId.trim(),
            'idle_sec': idleSec,
            'active': active,
          },
          timeout: const Duration(seconds: 4),
        );
        if (resp.statusCode != 200) continue;
        final body = jsonDecode(resp.body);
        if (body is Map && body['ok'] == true) {
          _activeBaseUrl = base;
          return RelayHeartbeatResult(
            revoked: body['revoked'] == true,
            reason: (body['reason'] ?? '').toString(),
            message: (body['message'] ?? '').toString(),
          );
        }
      } catch (_) {}
    }
    return null;
  }

  static Future<void> releaseRelaySlot({
    String leaseId = '',
    String ticketId = '',
  }) async {
    if (leaseId.trim().isEmpty && ticketId.trim().isEmpty) return;
    try {
      await _postJson(
        '$_activeBaseUrl/api/rp/relay/release',
        {
          'lease_id': leaseId.trim(),
          'ticket_id': ticketId.trim(),
        },
        timeout: const Duration(seconds: 2),
      );
    } catch (_) {}
  }

  static Future<List<WatchdogTaskItem>?> upsertWatchdogTask({
    required String token,
    String taskId = '',
    required String deviceId,
    String deviceName = '',
    String mode = 'screen_idle',
    WatchdogRegion region = const WatchdogRegion(),
    String windowTitle = '',
    String sensitivity = 'high',
    bool learnBackground = false,
    int idleSeconds = 180,
    String processName = '',
    String note = '',
    required bool active,
  }) async {
    if (token.trim().isEmpty) return null;
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base/api/rp/watchdog/task',
          {
            'task_id': taskId,
            'device_id': deviceId,
            'device_name': deviceName,
            'mode': mode,
            'region': region.toJson(),
            'window_title': windowTitle,
            'sensitivity': sensitivity,
            'learn_bg': learnBackground,
            'idle_seconds': idleSeconds,
            'process_name': processName,
            'note': note,
            'active': active,
          },
          bearerToken: token,
          timeout: const Duration(seconds: 5),
        );
        if (resp.statusCode != 200) continue;
        final body = jsonDecode(resp.body);
        if (body is Map && body['ok'] == true) {
          _activeBaseUrl = base;
          final rawTasks = body['tasks'];
          if (rawTasks is List) {
            return rawTasks
                .whereType<Map>()
                .map(WatchdogTaskItem.fromJson)
                .toList();
          }
          return const [];
        }
      } catch (_) {}
    }
    return null;
  }

  static Future<List<WatchdogTaskItem>?> listWatchdogTasks({
    required String token,
    String deviceId = '',
  }) async {
    if (token.trim().isEmpty) return null;
    final query = deviceId.trim().isEmpty
        ? ''
        : '?device_id=${Uri.encodeQueryComponent(deviceId.trim())}';
    for (final base in _candidateUrls()) {
      try {
        final resp = await _getJson(
          '$base/api/rp/watchdog/tasks$query',
          bearerToken: token,
          timeout: const Duration(seconds: 4),
        );
        if (resp.statusCode != 200) continue;
        final body = jsonDecode(resp.body);
        if (body is Map && body['ok'] == true) {
          _activeBaseUrl = base;
          final rawTasks = body['tasks'];
          if (rawTasks is List) {
            return rawTasks
                .whereType<Map>()
                .map(WatchdogTaskItem.fromJson)
                .toList();
          }
          return const [];
        }
      } catch (_) {}
    }
    return null;
  }

  static Future<WatchdogAlertItem?> pushWatchdogAlert({
    required String token,
    String taskId = '',
    required String deviceId,
    required String deviceName,
    required String mode,
    required String title,
    required String body,
  }) async {
    if (token.trim().isEmpty) return null;
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base/api/rp/watchdog/alert',
          {
            'task_id': taskId,
            'device_id': deviceId,
            'device_name': deviceName,
            'mode': mode,
            'title': title,
            'body': body,
          },
          bearerToken: token,
          timeout: const Duration(seconds: 5),
        );
        if (resp.statusCode != 200) continue;
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['ok'] == true && decoded['alert'] is Map) {
          _activeBaseUrl = base;
          return WatchdogAlertItem.fromJson(decoded['alert'] as Map);
        }
      } catch (_) {}
    }
    return null;
  }

  static Future<WatchdogAlertsPollResult?> pollWatchdogAlerts({
    required String token,
    required int sinceId,
  }) async {
    if (token.trim().isEmpty) return null;
    for (final base in _candidateUrls()) {
      try {
        final resp = await _getJson(
          '$base/api/rp/watchdog/alerts?since_id=$sinceId',
          bearerToken: token,
          timeout: const Duration(seconds: 4),
        );
        if (resp.statusCode != 200) continue;
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['ok'] == true) {
          _activeBaseUrl = base;
          final latest = (decoded['latest_id'] as num?)?.toInt() ?? sinceId;
          final rawAlerts = decoded['alerts'];
          final list = rawAlerts is List
              ? rawAlerts
                  .whereType<Map>()
                  .map(WatchdogAlertItem.fromJson)
                  .toList()
              : const <WatchdogAlertItem>[];
          return WatchdogAlertsPollResult(latestId: latest, alerts: list);
        }
      } catch (_) {}
    }
    return null;
  }

  static Future<bool> reportWatchdogWindows({
    required String token,
    required String deviceId,
    required List<String> titles,
  }) async {
    if (token.trim().isEmpty || deviceId.trim().isEmpty) return false;
    final windows = titles
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .take(24)
        .map((t) => {'title': t})
        .toList();
    for (final base in _candidateUrls()) {
      try {
        final resp = await _postJson(
          '$base/api/rp/watchdog/windows',
          {
            'device_id': deviceId.trim(),
            'windows': windows,
          },
          bearerToken: token,
          timeout: const Duration(seconds: 4),
        );
        if (resp.statusCode != 200) continue;
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['ok'] == true) {
          _activeBaseUrl = base;
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  static Future<List<String>?> listWatchdogWindows({
    required String token,
    required String deviceId,
  }) async {
    if (token.trim().isEmpty || deviceId.trim().isEmpty) return null;
    final q = Uri.encodeQueryComponent(deviceId.trim());
    for (final base in _candidateUrls()) {
      try {
        final resp = await _getJson(
          '$base/api/rp/watchdog/windows?device_id=$q',
          bearerToken: token,
          timeout: const Duration(seconds: 4),
        );
        if (resp.statusCode != 200) continue;
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['ok'] == true) {
          _activeBaseUrl = base;
          final raw = decoded['windows'];
          if (raw is List) {
            return raw
                .whereType<Map>()
                .map((e) => (e['title'] ?? '').toString().trim())
                .where((t) => t.isNotEmpty)
                .toList();
          }
          return const [];
        }
      } catch (_) {}
    }
    return null;
  }
}
