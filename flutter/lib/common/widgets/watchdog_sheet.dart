import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/remoteplay_directory.dart';
import 'package:flutter_hbb/common/screen_watchdog.dart';
import 'package:get/get.dart';

const _wdBg = Color(0xFF1A211D);
const _wdCard = Color(0xFF232C27);
const _wdLime = Color(0xFFD8EB87);
const _wdInk = Color(0xFF141B17);

/// Shows the Smart Screen Watchdog modal (Dialog on Desktop, BottomSheet on Mobile).
Future<void> showWatchdogSheet(
  BuildContext context, {
  required String deviceId,
  required String deviceName,
  bool restoreDisableSoftKeyboard = false,
}) async {
  final svc = ScreenWatchdogService.instance;
  svc.markAlertsRead();
  svc.refreshTasks();
  if (isDesktop) {
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black54,
      builder: (_) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(20),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480, maxHeight: 680),
          child: _WatchdogPanel(
            deviceId: deviceId,
            deviceName: deviceName,
            isBottomSheet: false,
          ),
        ),
      ),
    );
  } else {
    if (!isWeb && isAndroid) {
      await gFFI.invokeMethod('enable_soft_keyboard', true);
    }
    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (sheetCtx) => Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(sheetCtx).viewInsets.bottom,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetCtx).size.height * 0.85,
            ),
            child: _WatchdogPanel(
              deviceId: deviceId,
              deviceName: deviceName,
              isBottomSheet: true,
            ),
          ),
        ),
      );
    } finally {
      if (!isWeb && isAndroid && restoreDisableSoftKeyboard) {
        await gFFI.invokeMethod('enable_soft_keyboard', false);
      }
    }
  }
}

class _WatchdogPanel extends StatefulWidget {
  final String deviceId;
  final String deviceName;
  final bool isBottomSheet;

  const _WatchdogPanel({
    required this.deviceId,
    required this.deviceName,
    required this.isBottomSheet,
  });

  @override
  State<_WatchdogPanel> createState() => _WatchdogPanelState();
}

class _WatchdogPanelState extends State<_WatchdogPanel> {
  String _mode = 'screen_idle'; // screen_idle | screen_change | process_exit
  int _idleSeconds = 180;
  String _targetScope = 'region'; // region | window
  String _regionKey = 'full';
  String _sensitivity = 'high'; // high | standard
  bool _learnBackground = false;
  final TextEditingController _windowCtrl = TextEditingController();
  final TextEditingController _procCtrl =
      TextEditingController(text: 'python.exe');
  final TextEditingController _noteCtrl = TextEditingController();
  List<String> _remoteWindows = const [];
  bool _loadingWindows = false;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadRemoteWindows());
  }

  Future<void> _loadRemoteWindows() async {
    if (_loadingWindows) return;
    setState(() => _loadingWindows = true);
    final list = await ScreenWatchdogService.instance.fetchDeviceWindows(
      widget.deviceId,
    );
    if (!mounted) return;
    setState(() {
      _remoteWindows = list;
      _loadingWindows = false;
    });
  }

  static const _quickProcs = [
    'python.exe',
    'ffmpeg.exe',
    'StarRail.exe',
    'GenshinImpact.exe',
    'blender.exe',
    'cargo.exe',
  ];

  static const _regionPresets = <String, (String, WatchdogRegion)>{
    'full': ('全屏区域', WatchdogRegion(x: 0, y: 0, w: 1, h: 1)),
    'center': ('中央区域', WatchdogRegion(x: 0.2, y: 0.2, w: 0.6, h: 0.6)),
    'top': ('上半屏', WatchdogRegion(x: 0, y: 0, w: 1, h: 0.5)),
    'bottom': ('下半屏', WatchdogRegion(x: 0, y: 0.5, w: 1, h: 0.5)),
  };

  @override
  void dispose() {
    _windowCtrl.dispose();
    _procCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    if (_mode == 'process_exit' && _procCtrl.text.trim().isEmpty) {
      showToast('请输入要监听的进程名，例如 python.exe');
      return;
    }
    final isWindowScope =
        (_mode == 'screen_idle' || _mode == 'screen_change') &&
            _targetScope == 'window';
    if (isWindowScope && _windowCtrl.text.trim().isEmpty) {
      showToast('请选择一个窗口，或输入窗口标题关键词');
      return;
    }
    setState(() => _submitting = true);
    final region = _regionPresets[_regionKey]?.$2 ?? const WatchdogRegion();
    final ok = await ScreenWatchdogService.instance.createTask(
      deviceId: widget.deviceId,
      deviceName: widget.deviceName,
      mode: _mode,
      region: region,
      windowTitle: isWindowScope ? _windowCtrl.text.trim() : '',
      sensitivity: _sensitivity,
      learnBackground: _learnBackground,
      idleSeconds: _idleSeconds,
      processName: _mode == 'process_exit'
          ? sanitizeProcessName(_procCtrl.text)
          : '',
      note: _noteCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() => _submitting = false);
    if (ok) {
      showToast('智能盯屏已开启！断开远控后也会直接推送 PC / 手机系统通知');
    } else {
      showToast('开启失败：请先登录同账户账号并检查网络');
    }
  }

  Future<void> _sendTest() async {
    final ok = await ScreenWatchdogService.instance.sendTestAlert(
      deviceId: widget.deviceId,
      deviceName: widget.deviceName,
    );
    showToast(ok ? '已发送测试通知，PC 与手机状态栏将在数秒内弹出' : '发送失败：请先登录账户');
  }

  @override
  Widget build(BuildContext context) {
    final svc = ScreenWatchdogService.instance;
    final radius = widget.isBottomSheet
        ? const BorderRadius.vertical(top: Radius.circular(18))
        : BorderRadius.circular(16);
    return Container(
      decoration: BoxDecoration(
        color: _wdBg,
        borderRadius: radius,
        border: Border.all(color: const Color(0x45D8EB87), width: 1),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 10, 10),
              child: Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: const Color(0x28D8EB87),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(
                      Icons.radar_rounded,
                      color: _wdLime,
                      size: 19,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '智能盯屏看守 · 直推 PC/手机通知',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '目标电脑：${widget.deviceName} (${widget.deviceId})',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white60,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: _sendTest,
                    style: TextButton.styleFrom(
                      foregroundColor: _wdLime,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                    ),
                    child: const Text(
                      '测试通知',
                      style: TextStyle(fontSize: 11.5),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white60, size: 19),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Colors.white12),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '选择盯屏触发条件（断开远控省电也能实时提醒）',
                      style: TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _modeTab(
                            id: 'screen_idle',
                            icon: Icons.hourglass_bottom_rounded,
                            title: '画面静止',
                            sub: '训练/渲染停了',
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _modeTab(
                            id: 'screen_change',
                            icon: Icons.motion_photos_on_rounded,
                            title: '画面变动',
                            sub: '排队/弹窗来了',
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _modeTab(
                            id: 'process_exit',
                            icon: Icons.terminal_rounded,
                            title: '进程结束',
                            sub: '程序跑完/闪退',
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (_mode == 'screen_idle') ...[
                      _subLabel('静止超时阈值'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final sec in [60, 180, 300, 600])
                            _chip(
                              label: '${sec ~/ 60} 分钟',
                              selected: _idleSeconds == sec,
                              onTap: () => setState(() => _idleSeconds = sec),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                    ],
                    if (_mode == 'screen_idle' || _mode == 'screen_change') ...[
                      _subLabel('盯屏目标范围'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          _chip(
                            label: '按屏幕区域',
                            selected: _targetScope == 'region',
                            onTap: () => setState(() => _targetScope = 'region'),
                          ),
                          _chip(
                            label: '指定单个窗口（抗动态壁纸）',
                            selected: _targetScope == 'window',
                            onTap: () {
                              setState(() => _targetScope = 'window');
                              if (_remoteWindows.isEmpty) {
                                unawaited(_loadRemoteWindows());
                              }
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (_targetScope == 'region') ...[
                        _subLabel('监控屏幕区域'),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final entry in _regionPresets.entries)
                              _chip(
                                label: entry.value.$1,
                                selected: _regionKey == entry.key,
                                onTap: () =>
                                    setState(() => _regionKey = entry.key),
                              ),
                          ],
                        ),
                      ] else ...[
                        Row(
                          children: [
                            Expanded(
                              child: _subLabel('选择目标电脑当前打开的窗口'),
                            ),
                            TextButton.icon(
                              onPressed:
                                  _loadingWindows ? null : _loadRemoteWindows,
                              style: TextButton.styleFrom(
                                foregroundColor: _wdLime,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              icon: const Icon(Icons.refresh_rounded, size: 14),
                              label: Text(
                                _loadingWindows ? '刷新中...' : '刷新列表',
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        if (_loadingWindows && _remoteWindows.isEmpty)
                          const Padding(
                            padding: EdgeInsets.only(bottom: 8),
                            child: Text(
                              '正在读取目标电脑打开的窗口...',
                              style: TextStyle(
                                color: Colors.white54,
                                fontSize: 11.5,
                              ),
                            ),
                          )
                        else if (_remoteWindows.isEmpty)
                          const Padding(
                            padding: EdgeInsets.only(bottom: 8),
                            child: Text(
                              '暂未获取到窗口列表（请确保电脑端已升级至 v1.3.2 并登录同账号，或直接输入窗口标题关键词）',
                              style: TextStyle(
                                color: Colors.white54,
                                fontSize: 11,
                              ),
                            ),
                          )
                        else ...[
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final title in _remoteWindows)
                                _chip(
                                  label: title.length > 26
                                      ? '${title.substring(0, 26)}…'
                                      : title,
                                  selected: _windowCtrl.text.trim() == title,
                                  onTap: () =>
                                      setState(() => _windowCtrl.text = title),
                                ),
                            ],
                          ),
                          const SizedBox(height: 8),
                        ],
                        TextField(
                          controller: _windowCtrl,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                          ),
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: '可点选上方窗口，或手输标题关键词（如 PowerShell / Blender）',
                            hintStyle: const TextStyle(color: Colors.white38),
                            filled: true,
                            fillColor: _wdCard,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide.none,
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          '独立窗口采帧：只盯选定窗口自身画面，忽略动态壁纸与其它窗口干扰，被遮挡也可持续监控（请保持目标窗口非最小化）。',
                          style: TextStyle(color: Colors.white54, fontSize: 11),
                        ),
                      ],
                      const SizedBox(height: 10),
                      _subLabel('自研微变识别灵敏度'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          _chip(
                            label: '高敏微变（PR进度条/小字/变色）',
                            selected: _sensitivity == 'high',
                            onTap: () => setState(() => _sensitivity = 'high'),
                          ),
                          _chip(
                            label: '标准抗噪',
                            selected: _sensitivity == 'standard',
                            onTap: () =>
                                setState(() => _sensitivity = 'standard'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      InkWell(
                        onTap: () => setState(
                          () => _learnBackground = !_learnBackground,
                        ),
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: _wdCard,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: _learnBackground
                                  ? const Color(0x70D8EB87)
                                  : Colors.white12,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                _learnBackground
                                    ? Icons.auto_awesome_rounded
                                    : Icons.auto_awesome_outlined,
                                color: _learnBackground
                                    ? _wdLime
                                    : Colors.white54,
                                size: 17,
                              ),
                              const SizedBox(width: 8),
                              const Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '动态背景自学习（抗动态壁纸 / 飘雪）',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      '开启后前 15 秒自动学习屏蔽循环动画与飘雪区域',
                                      style: TextStyle(
                                        color: Colors.white54,
                                        fontSize: 10.5,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Switch.adaptive(
                                value: _learnBackground,
                                activeColor: _wdLime,
                                onChanged: (v) =>
                                    setState(() => _learnBackground = v),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (_mode == 'process_exit') ...[
                      _subLabel('目标 Windows 进程名'),
                      const SizedBox(height: 6),
                      TextField(
                        controller: _procCtrl,
                        style: const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: '例如 python.exe / ffmpeg.exe',
                          hintStyle: const TextStyle(color: Colors.white38),
                          filled: true,
                          fillColor: _wdCard,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide.none,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final p in _quickProcs)
                            _chip(
                              label: p,
                              selected: _procCtrl.text.trim().toLowerCase() ==
                                  p.toLowerCase(),
                              onTap: () => setState(() => _procCtrl.text = p),
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 12),
                    _subLabel('备注标签（可选，显示在通知正文）'),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _noteCtrl,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '例如：宿舍模型训练 / 星铁挂机 / 视频导出',
                        hintStyle: const TextStyle(color: Colors.white38),
                        filled: true,
                        fillColor: _wdCard,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: _submitting ? null : _submit,
                        style: FilledButton.styleFrom(
                          backgroundColor: _wdLime,
                          foregroundColor: _wdInk,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(11),
                          ),
                        ),
                        icon: Icon(
                          _submitting
                              ? Icons.hourglass_top_rounded
                              : Icons.notifications_active_rounded,
                          size: 18,
                        ),
                        label: Text(
                          _submitting
                              ? '正在下发盯屏规则...'
                              : '开启智能盯屏（触发直推 PC / 手机通知）',
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Obx(() {
                      final tasks = svc.activeTasks
                          .where((t) => t.deviceId == widget.deviceId)
                          .toList();
                      final alerts = svc.recentAlerts.take(5).toList();
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (tasks.isNotEmpty) ...[
                            _subLabel('当前运行中的盯屏任务（${tasks.length}）'),
                            const SizedBox(height: 6),
                            for (final t in tasks)
                              Container(
                                margin: const EdgeInsets.only(bottom: 6),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: _wdCard,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: const Color(0x40D8EB87),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    const Icon(
                                      Icons.sensors_rounded,
                                      color: _wdLime,
                                      size: 16,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        _describeTask(t),
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                    TextButton(
                                      onPressed: () => svc.cancelTask(t.taskId),
                                      style: TextButton.styleFrom(
                                        foregroundColor: Colors.redAccent,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 2,
                                        ),
                                        minimumSize: Size.zero,
                                      ),
                                      child: const Text(
                                        '取消',
                                        style: TextStyle(fontSize: 11.5),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            const SizedBox(height: 10),
                          ],
                          if (alerts.isNotEmpty) ...[
                            _subLabel('最近触发的提醒记录'),
                            const SizedBox(height: 6),
                            for (final a in alerts)
                              Container(
                                margin: const EdgeInsets.only(bottom: 6),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF1E2622),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            a.title,
                                            style: const TextStyle(
                                              color: _wdLime,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            a.body,
                                            style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 11.5,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (a.deviceId.isNotEmpty)
                                      TextButton(
                                        onPressed: () {
                                          Navigator.of(context).pop();
                                          connect(context, a.deviceId);
                                        },
                                        child: const Text(
                                          '连接',
                                          style: TextStyle(
                                            color: _wdLime,
                                            fontSize: 11.5,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                          ],
                        ],
                      );
                    }),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _describeTask(WatchdogTaskItem t) {
    final note = t.note.isNotEmpty ? ' · ${t.note}' : '';
    final win = t.windowTitle.isNotEmpty ? ' [窗口: ${t.windowTitle}]' : '';
    final alg = t.mode == 'process_exit'
        ? ''
        : '${t.sensitivity == 'high' ? ' [高敏]' : ''}${t.learnBackground ? ' [背景自学习]' : ''}';
    switch (t.mode) {
      case 'process_exit':
        return '监听进程结束：${t.processName}$note';
      case 'screen_change':
        return '监听画面变动$win$alg$note';
      default:
        return '监听画面静止 >= ${t.idleSeconds ~/ 60} 分钟$win$alg$note';
    }
  }

  Widget _subLabel(String text) => Text(
        text,
        style: const TextStyle(
          color: Colors.white60,
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
        ),
      );

  Widget _modeTab({
    required String id,
    required IconData icon,
    required String title,
    required String sub,
  }) {
    final selected = _mode == id;
    return InkWell(
      onTap: () => setState(() => _mode = id),
      borderRadius: BorderRadius.circular(11),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        decoration: BoxDecoration(
          color: selected ? const Color(0x28D8EB87) : _wdCard,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: selected ? _wdLime : Colors.white12,
          ),
        ),
        child: Column(
          children: [
            Icon(icon, color: selected ? _wdLime : Colors.white60, size: 19),
            const SizedBox(height: 4),
            Text(
              title,
              style: TextStyle(
                color: selected ? _wdLime : Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 1),
            Text(
              sub,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white54, fontSize: 10),
            ),
          ],
        ),
      ),
    );
  }

  Widget _chip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? _wdLime : _wdCard,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: selected ? _wdLime : Colors.white12),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? _wdInk : Colors.white70,
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
