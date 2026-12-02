import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/server_model.dart';

class RemotePlayConsentCard extends StatelessWidget {
  const RemotePlayConsentCard({
    super.key,
    required this.client,
    required this.onAccept,
    required this.onReject,
    this.onAcceptElevate,
    this.compact = false,
  });

  final Client client;
  final VoidCallback onAccept;
  final VoidCallback onReject;
  final VoidCallback? onAcceptElevate;
  final bool compact;

  String get _sessionTypeLabel {
    if (client.isFileTransfer) return '文件传输';
    if (client.isViewCamera) return '查看摄像头';
    if (client.isTerminal) return '远程终端';
    return '远程桌面控制';
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final requesterName =
        client.name.trim().isEmpty ? client.peerId : client.name.trim();

    return Container(
      decoration: BoxDecoration(
        color: dark ? const Color(0xff1e2420) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: MyTheme.workspaceLime.withOpacity(dark ? 0.45 : 0.9),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(dark ? 0.35 : 0.08),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: MyTheme.workspaceInk,
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 12 : 16,
              vertical: compact ? 10 : 12,
            ),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: MyTheme.workspaceLime,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Icon(
                    Icons.verified_user_outlined,
                    color: MyTheme.workspaceInk,
                    size: 17,
                  ),
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    '设备 ID 远控请求',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: MyTheme.workspaceLime.withOpacity(0.18),
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(
                        color: MyTheme.workspaceLime.withOpacity(0.55)),
                  ),
                  child: Text(
                    _sessionTypeLabel,
                    style: const TextStyle(
                      color: MyTheme.workspaceLime,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.all(compact ? 12 : 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: compact ? 18 : 22,
                      backgroundColor: MyTheme.workspaceInk.withOpacity(0.1),
                      child: Icon(
                        Icons.devices_other_rounded,
                        color: dark ? MyTheme.workspaceLime : MyTheme.workspaceInk,
                        size: compact ? 18 : 22,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            requesterName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: compact ? 15 : 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '设备 ID：${client.peerId}',
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.onSurface.withOpacity(0.68),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerHighest.withOpacity(0.5),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline,
                        size: 16,
                        color: colors.onSurface.withOpacity(0.75),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '对方通过设备 ID 申请连接本机，请确认对方身份。',
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.onSurface.withOpacity(0.8),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                if (onAcceptElevate != null) ...[
                  SizedBox(
                    height: 36,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.green[700],
                        foregroundColor: Colors.white,
                      ),
                      onPressed: onAcceptElevate,
                      icon: const Icon(Icons.security_rounded, size: 16),
                      label: const Text('同意并提权'),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 38,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: colors.error,
                            side: BorderSide(
                                color: colors.error.withOpacity(0.65)),
                          ),
                          onPressed: onReject,
                          icon: const Icon(Icons.close, size: 17),
                          label: const Text('拒绝'),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: SizedBox(
                        height: 38,
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: MyTheme.workspaceInk,
                            foregroundColor: MyTheme.workspaceLime,
                          ),
                          onPressed: onAccept,
                          icon: const Icon(Icons.check, size: 17),
                          label: const Text('同意远控'),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
