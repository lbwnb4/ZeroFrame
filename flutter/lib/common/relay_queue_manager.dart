import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/remoteplay_directory.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

class _ActiveRelaySession {
  _ActiveRelaySession({
    required this.peerId,
    required this.leaseId,
    required this.maxMbps,
    required this.idleTimeoutSec,
    required this.isVip,
  }) : lastActiveAt = DateTime.now();

  final String peerId;
  final String leaseId;
  final int maxMbps;
  final int idleTimeoutSec;
  final bool isVip;
  DateTime lastActiveAt;
  bool confirmedDirect = false;
  Timer? heartbeatTimer;
  Future<void> Function(String reason)? onRevoked;
}

class RelayQueueManager {
  static final Map<String, _ActiveRelaySession> _sessions = {};

  static String _normPeer(String peerId) => peerId.trim().replaceAll(' ', '');

  static void touchActivity(String peerId) {
    final key = _normPeer(peerId);
    final s = _sessions[key];
    if (s != null) {
      s.lastActiveAt = DateTime.now();
    }
  }

  static void attachSession(
    String peerId, {
    required Future<void> Function(String reason) onRevoked,
  }) {
    final key = _normPeer(peerId);
    final s = _sessions[key];
    if (s == null) return;
    s.onRevoked = onRevoked;
    _startHeartbeat(s);
  }

  /// Called once Rust reports the real transport mode (direct LAN/P2P vs relay).
  /// Direct connections immediately release their relay slot so only real relay
  /// sessions consume the 15 concurrent slots.
  static void onConnectionMode(
    String peerId, {
    required bool direct,
    required String streamType,
  }) {
    final key = _normPeer(peerId);
    if (key.isEmpty) return;

    // Report accurate transport type to directory analytics.
    final normalizedStream = streamType.toLowerCase();
    final connType = direct
        ? 'P2P_UDP'
        : ((normalizedStream.contains('udp') ||
                normalizedStream.contains('quic'))
            ? 'RELAY_UDP'
            : 'RELAY_TCP');
    unawaited(_reportAccurateConnType(key, connType));

    final s = _sessions[key];
    if (s == null) return;
    if (direct && !s.confirmedDirect) {
      s.confirmedDirect = true;
      s.heartbeatTimer?.cancel();
      s.heartbeatTimer = null;
      final leaseId = s.leaseId;
      _sessions.remove(key);
      unawaited(RemotePlayDirectoryClient.releaseRelaySlot(leaseId: leaseId));
      return;
    }
    if (!direct) {
      _startHeartbeat(s);
    }
  }

  static Future<void> _reportAccurateConnType(
      String peerId, String connType) async {
    try {
      final token =
          bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();
      if (token.isEmpty) return;
      final myId = (await bind.mainGetMyId()).trim();
      if (myId.isEmpty) return;
      await RemotePlayDirectoryClient.reportSession(
        token: token,
        controllerId: myId,
        controlledId: peerId,
        connType: connType,
        event: 'start',
      );
    } catch (_) {}
  }

  static void _startHeartbeat(_ActiveRelaySession s) {
    if (s.heartbeatTimer != null || s.confirmedDirect) return;
    s.heartbeatTimer = Timer.periodic(const Duration(seconds: 20), (_) async {
      final current = _sessions[s.peerId];
      if (current == null || current.leaseId != s.leaseId) {
        s.heartbeatTimer?.cancel();
        return;
      }
      final idleSec = DateTime.now().difference(s.lastActiveAt).inSeconds;
      if (!s.isVip && idleSec >= s.idleTimeoutSec) {
        final msg = '已连续 ${(s.idleTimeoutSec / 60).round()} 分钟无操作，已自动断开以释放中继名额给下一位用户';
        await _revokeLocal(s, msg);
        return;
      }
      final res = await RemotePlayDirectoryClient.heartbeatRelaySlot(
        leaseId: s.leaseId,
        idleSec: idleSec,
        active: idleSec < 25,
      );
      if (res != null && res.revoked) {
        await _revokeLocal(
          s,
          res.message.isNotEmpty
              ? res.message
              : '中继席位已释放，当前远程会话已自动断开',
        );
      }
    });
  }

  static Future<void> _revokeLocal(_ActiveRelaySession s, String msg) async {
    s.heartbeatTimer?.cancel();
    s.heartbeatTimer = null;
    _sessions.remove(s.peerId);
    unawaited(RemotePlayDirectoryClient.releaseRelaySlot(leaseId: s.leaseId));
    showToast(msg);
    try {
      await s.onRevoked?.call(msg);
    } catch (_) {}
  }

  static void releasePeer(String peerId) {
    final key = _normPeer(peerId);
    if (key.isEmpty) return;
    final s = _sessions.remove(key);
    if (s == null) return;
    s.heartbeatTimer?.cancel();
    s.heartbeatTimer = null;
    unawaited(RemotePlayDirectoryClient.releaseRelaySlot(leaseId: s.leaseId));
  }

  /// Acquires a relay slot (up to 15 concurrent, 10 Mbps cap, 30-min idle release).
  /// If all slots are busy, displays an interactive live FIFO queue dialog until
  /// promoted or cancelled by the user.
  static Future<bool> ensureSlotOrQueue(
    BuildContext context, {
    required String peerId,
  }) async {
    final key = _normPeer(peerId);
    if (key.isEmpty) return true;

    final myId = (await bind.mainGetMyId()).trim();
    final token =
        bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();

    final first = await RemotePlayDirectoryClient.acquireRelaySlot(
      token: token,
      controllerId: myId.isEmpty ? 'unknown' : myId,
      controlledId: key,
    );

    // Graceful degradation if directory is temporarily unreachable (LAN direct still works).
    if (!first.reachable) return true;
    if (first.granted) {
      _registerGranted(key, first);
      return true;
    }
    if (!first.queued || !context.mounted) {
      return true;
    }

    var latest = first;
    var cancelled = false;
    Timer? pollTimer;

    final promoted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          pollTimer ??= Timer.periodic(const Duration(seconds: 3), (_) async {
            if (cancelled) return;
            final next = await RemotePlayDirectoryClient.acquireRelaySlot(
              token: token,
              ticketId: latest.ticketId,
              controllerId: myId.isEmpty ? 'unknown' : myId,
              controlledId: key,
            );
            if (cancelled) return;
            if (!next.reachable) return;
            if (next.granted) {
              pollTimer?.cancel();
              _registerGranted(key, next);
              if (dialogCtx.mounted) Navigator.pop(dialogCtx, true);
              return;
            }
            if (next.queued && dialogCtx.mounted) {
              setDialogState(() => latest = next);
            }
          });

          final estMin = (latest.estWaitSec / 60).ceil().clamp(1, 30);
          final idleMin = (latest.idleTimeoutSec / 60).round();
          return AlertDialog(
            title: const Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2.2),
                ),
                SizedBox(width: 10),
                Text('中继通道排队中'),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当前中继并发已满（${latest.activeCount} / ${latest.maxConcurrent} 台设备），系统已为你自动排队，前面释放名额后将立即接入：',
                    style: const TextStyle(fontSize: 13.5),
                  ),
                  const SizedBox(height: 14),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Theme.of(dialogCtx)
                          .colorScheme
                          .surfaceContainerHighest
                          .withOpacity(0.6),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '当前排队位次：第 ${latest.position} 位（前方 ${latest.ahead} 人）',
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '预计等待：约 $estMin 分钟 · 总排队人数：${latest.queueLength}',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '中继规则：单路最高 ${latest.maxMbps} Mbps · 满 $idleMin 分钟无操作自动让位',
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(dialogCtx)
                                .colorScheme
                                .onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  cancelled = true;
                  pollTimer?.cancel();
                  unawaited(RemotePlayDirectoryClient.releaseRelaySlot(
                      ticketId: latest.ticketId));
                  Navigator.pop(dialogCtx, false);
                },
                child: const Text('取消排队'),
              ),
            ],
          );
        },
      ),
    );
    pollTimer?.cancel();
    return promoted == true;
  }

  static void _registerGranted(String peerId, RelayAcquireResult res) {
    _sessions[peerId]?.heartbeatTimer?.cancel();
    final session = _ActiveRelaySession(
      peerId: peerId,
      leaseId: res.leaseId,
      maxMbps: res.maxMbps,
      idleTimeoutSec: res.idleTimeoutSec,
      isVip: res.isVip,
    );
    _sessions[peerId] = session;
    _startHeartbeat(session);
  }
}
