import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/watchdog_sheet.dart';
import 'package:flutter_hbb/common/wireless_display_mode.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';

const _ccBg = MyTheme.workspaceInk;
const _ccAccent = MyTheme.accent;
const _ccLime = MyTheme.workspaceLime;

class DesktopControlCenterButton extends StatelessWidget {
  final DesktopTabController tabController;

  const DesktopControlCenterButton({
    super.key,
    required this.tabController,
  });

  RemotePage? _currentRemotePage() {
    final tabs = tabController.state.value.tabs;
    if (tabs.isEmpty) return null;
    final page = tabController.state.value.selectedTabInfo.page;
    return page is RemotePage ? page : null;
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Obx(() {
      final remotePage = _currentRemotePage();
      if (remotePage == null) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: Tooltip(
          message: '打开控制中心',
          child: Material(
            color: dark ? const Color(0xFF2B352F) : const Color(0xFFEFF3E4),
            borderRadius: BorderRadius.circular(11),
            child: InkWell(
              borderRadius: BorderRadius.circular(11),
              onTap: () => showDesktopControlCenter(
                context,
                ffi: remotePage.ffi,
                peerId: remotePage.id,
              ),
              child: Container(
                height: 22,
                padding: const EdgeInsets.symmetric(horizontal: 9),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color: dark
                        ? _ccLime.withOpacity(0.45)
                        : _ccAccent.withOpacity(0.35),
                    width: 0.8,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.tune_rounded,
                      size: 13,
                      color: dark ? _ccLime : _ccAccent,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '控制中心',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: dark ? _ccLime : _ccBg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    });
  }
}

Future<void> showDesktopControlCenter(
  BuildContext context, {
  required FFI ffi,
  required String peerId,
}) async {
  final sessionId = ffi.sessionId;
  final storedFps =
      await bind.sessionGetOption(sessionId: sessionId, arg: 'custom-fps');
  final storedCodec = await bind.sessionGetOption(
          sessionId: sessionId, arg: kOptionCodecPreference) ??
      'auto';
  final storedQuality =
      await bind.sessionGetImageQuality(sessionId: sessionId) ??
          kRemoteImageQualityBalanced;
  final storedViewStyle =
      await bind.sessionGetViewStyle(sessionId: sessionId) ??
          kRemoteViewStyleAdaptive;
  final altCodecsRaw =
      await bind.sessionAlternativeCodecs(sessionId: sessionId);
  final availableCodecs = <String, bool>{
    'h265': true,
    'h264': true,
    'vp9': true,
    'av1': true,
  };
  try {
    final parsed = jsonDecode(altCodecsRaw);
    if (parsed is Map) {
      availableCodecs['h265'] = parsed['h265'] == true;
      availableCodecs['h264'] = parsed['h264'] == true;
      availableCodecs['av1'] = parsed['av1'] == true;
    }
  } catch (_) {}

  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierColor: Colors.black38,
    builder: (dialogCtx) => Align(
      alignment: Alignment.topRight,
      child: Padding(
        padding: const EdgeInsets.only(top: 38, right: 14, left: 14, bottom: 14),
        child: Material(
          color: Colors.transparent,
          child: _DesktopControlCenterPanel(
            ffi: ffi,
            peerId: peerId,
            initialFps: int.tryParse(storedFps ?? '') ?? 0,
            initialCodec: storedCodec.isEmpty ? 'auto' : storedCodec,
            initialQuality: storedQuality,
            initialViewStyle: storedViewStyle,
            availableCodecs: availableCodecs,
            onClose: () => Navigator.of(dialogCtx).pop(),
            onDisconnect: () {
              Navigator.of(dialogCtx).pop();
              closeConnection(id: peerId);
            },
          ),
        ),
      ),
    ),
  );
}

class _DesktopControlCenterPanel extends StatefulWidget {
  final FFI ffi;
  final String peerId;
  final int initialFps;
  final String initialCodec;
  final String initialQuality;
  final String initialViewStyle;
  final Map<String, bool> availableCodecs;
  final VoidCallback onClose;
  final VoidCallback onDisconnect;

  const _DesktopControlCenterPanel({
    required this.ffi,
    required this.peerId,
    required this.initialFps,
    required this.initialCodec,
    required this.initialQuality,
    required this.initialViewStyle,
    required this.availableCodecs,
    required this.onClose,
    required this.onDisconnect,
  });

  @override
  State<_DesktopControlCenterPanel> createState() =>
      _DesktopControlCenterPanelState();
}

class _DesktopControlCenterPanelState
    extends State<_DesktopControlCenterPanel> {
  static const List<int> _fpsOptions = [0, 30, 60, 90, 120, 144, 240];

  late int _fps;
  late String _codec;
  late String _quality;
  late String _viewStyle;
  late bool _audioDisabled;
  late bool _showQualityMonitor;
  late bool _i444;

  SessionID get _sessionId => widget.ffi.sessionId;

  @override
  void initState() {
    super.initState();
    _fps = _fpsOptions.contains(widget.initialFps) ? widget.initialFps : 0;
    _codec = widget.initialCodec;
    _quality = widget.initialQuality;
    _viewStyle = widget.initialViewStyle;
    _audioDisabled = bind.sessionGetToggleOptionSync(
      sessionId: _sessionId,
      arg: 'disable-audio',
    );
    _showQualityMonitor = bind.sessionGetToggleOptionSync(
      sessionId: _sessionId,
      arg: 'show-quality-monitor',
    );
    _i444 = bind.sessionGetToggleOptionSync(
      sessionId: _sessionId,
      arg: kOptionI444,
    );
  }

  String? _preferredPrivacyImplKey(PeerInfo pi) {
    final impls = pi.platformAdditions[kPlatformAdditionsSupportedPrivacyModeImpl]
        as List<dynamic>?;
    if (impls == null || impls.isEmpty) {
      return pi.platform == kPeerPlatformWindows
          ? kPrivacyModeImplExcludeFromCapture
          : null;
    }
    for (final entry in impls) {
      if (entry is List && entry.isNotEmpty) {
        final k = entry[0].toString();
        if (k == kPrivacyModeImplExcludeFromCapture) return k;
      }
    }
    final first = impls.first;
    if (first is List && first.isNotEmpty) return first[0].toString();
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final pi = widget.ffi.ffiModel.pi;
    final peerTitle = pi.hostname.isNotEmpty ? pi.hostname : widget.peerId;
    final recordingModel = widget.ffi.recordingModel;
    final canRecord = recordingModel.start ||
        widget.ffi.ffiModel.permissions['recording'] != false;
    final privacyModeState = PrivacyModeState.find(widget.peerId);
    final privacyImplKey = _preferredPrivacyImplKey(pi);
    final canPrivacyMode = !widget.ffi.ffiModel.viewOnly &&
        privacyImplKey != null &&
        (widget.ffi.ffiModel.permissions['privacy_mode'] != false ||
            privacyModeState.isNotEmpty);

    return Container(
      width: 460,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height - 60,
      ),
      decoration: BoxDecoration(
        color: const Color(0xF8252D29),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x38D8EB87), width: 1),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 24,
            offset: Offset(0, 8),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 10, 10),
            child: Row(
              children: [
                const Icon(Icons.tune_rounded, color: _ccLime, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '控制中心',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        peerTitle,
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
                GestureDetector(
                  onTap: widget.onDisconnect,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0x33FF4D4F),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: const Color(0x88FF4D4F),
                        width: 0.8,
                      ),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.power_settings_new_rounded,
                            color: Color(0xFFFF7875), size: 14),
                        SizedBox(width: 4),
                        Text(
                          '断开',
                          style: TextStyle(
                            color: Color(0xFFFF7875),
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  icon:
                      const Icon(Icons.close, color: Colors.white70, size: 18),
                  onPressed: widget.onClose,
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: Color(0x1FFFFFFF)),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AnimatedBuilder(
                    animation: recordingModel,
                    builder: (_, __) => Obx(() {
                      final isFs = stateGlobal.fullscreen.isTrue;
                      final tiles = <Widget>[
                        _actionTile(
                          icon: isFs
                              ? Icons.fullscreen_exit_rounded
                              : Icons.fullscreen_rounded,
                          label: isFs ? '退出全屏' : '全屏显示',
                          active: isFs,
                          onTap: () {
                            widget.onClose();
                            stateGlobal.setFullscreen(!isFs);
                          },
                        ),
                        _actionTile(
                          icon: _audioDisabled
                              ? Icons.volume_off_rounded
                              : Icons.volume_up_rounded,
                          label: _audioDisabled ? '已静音' : '远程声音',
                          active: !_audioDisabled,
                          onTap: () {
                            bind.sessionToggleOption(
                              sessionId: _sessionId,
                              value: 'disable-audio',
                            );
                            setState(() => _audioDisabled = !_audioDisabled);
                          },
                        ),
                        _actionTile(
                          icon: Icons.monitor_heart_outlined,
                          label: _showQualityMonitor ? '关闭监控' : '性能监控',
                          active: _showQualityMonitor,
                          onTap: () async {
                            await bind.sessionToggleOption(
                              sessionId: _sessionId,
                              value: 'show-quality-monitor',
                            );
                            widget.ffi.qualityMonitorModel
                                .checkShowQualityMonitor(_sessionId);
                            setState(() =>
                                _showQualityMonitor = !_showQualityMonitor);
                          },
                        ),
                        if (canPrivacyMode)
                          _actionTile(
                            icon: privacyModeState.isNotEmpty
                                ? Icons.visibility_off_rounded
                                : Icons.privacy_tip_outlined,
                            label: privacyModeState.isNotEmpty
                                ? '关闭隐私屏'
                                : '隐私屏',
                            active: privacyModeState.isNotEmpty,
                            onTap: () {
                              final turningOn = privacyModeState.isEmpty;
                              final key = turningOn
                                  ? privacyImplKey
                                  : privacyModeState.value;
                              bind.sessionTogglePrivacyMode(
                                sessionId: _sessionId,
                                implKey: key,
                                on: turningOn,
                              );
                            },
                          ),
                        if (pi.platform == kPeerPlatformWindows)
                          _actionTile(
                            icon: Icons.radar_rounded,
                            label: '智能盯屏',
                            active: false,
                            onTap: () {
                              widget.onClose();
                              showWatchdogSheet(
                                context,
                                deviceId: widget.peerId,
                                deviceName: peerTitle,
                              );
                            },
                          ),
                        if (canRecord)
                          _actionTile(
                            icon: recordingModel.start
                                ? Icons.stop_circle_rounded
                                : Icons.fiber_manual_record_rounded,
                            label: recordingModel.start ? '停止录制' : '录制屏幕',
                            active: recordingModel.start,
                            danger: recordingModel.start,
                            onTap: () => recordingModel.toggle(),
                          ),
                      ];
                      return GridView.count(
                        crossAxisCount: tiles.length.clamp(1, 5),
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        childAspectRatio: 1.32,
                        children: tiles,
                      );
                    }),
                  ),
                  AnimatedBuilder(
                    animation: widget.ffi.ffiModel,
                    builder: (_, __) {
                      final curPi = widget.ffi.ffiModel.pi;
                      final curDisplays = curPi.displays;
                      final primaryIdx = primaryDisplayIndexOf(curPi);
                      final curSupportsVdd = !widget.ffi.ffiModel.viewOnly &&
                          curPi.platform == kPeerPlatformWindows &&
                          (curPi.isAmyuniIdd || curPi.isRustDeskIdd);
                      final curVddCount = curPi.isAmyuniIdd
                          ? curPi.amyuniVirtualDisplayCount
                          : curPi.RustDeskVirtualDisplays.length;
                      if (curDisplays.length <= 1 && !curSupportsVdd) {
                        return const SizedBox.shrink();
                      }
                      final wirelessCtrl = WirelessDisplayController.instance;
                      final localSpec = wirelessCtrl.detectLocalSpec(context);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 14),
                          _sectionLabel(
                            curSupportsVdd && curVddCount > 0
                                ? '多屏与无线副屏（已开 $curVddCount 块虚拟屏）'
                                : '多屏与无线副屏',
                          ),
                          const SizedBox(height: 8),
                          Obx(() {
                            final inPrivacy = privacyModeState.isNotEmpty;
                            final isWirelessOn =
                                wirelessCtrl.isActive(widget.peerId, curPi);
                            final canToggleWireless = !inPrivacy &&
                                (isWirelessOn || curVddCount < 4);
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (curSupportsVdd) ...[
                                  InkWell(
                                    onTap: canToggleWireless
                                        ? () {
                                            if (isWirelessOn) {
                                              wirelessCtrl.exit(
                                                ffi: widget.ffi,
                                                peerId: widget.peerId,
                                              );
                                            } else {
                                              wirelessCtrl.enter(
                                                context: context,
                                                ffi: widget.ffi,
                                                peerId: widget.peerId,
                                              );
                                            }
                                            widget.onClose();
                                          }
                                        : null,
                                    borderRadius: BorderRadius.circular(10),
                                    child: Container(
                                      width: double.infinity,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 9,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isWirelessOn
                                            ? const Color(0x28D8EB87)
                                            : const Color(0xFF1F2723),
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(
                                          color: isWirelessOn
                                              ? _ccLime
                                              : const Color(0x45D8EB87),
                                        ),
                                      ),
                                      child: Row(
                                        children: [
                                          Icon(
                                            isWirelessOn
                                                ? Icons.cast_connected_rounded
                                                : Icons.add_to_queue_rounded,
                                            size: 18,
                                            color: canToggleWireless
                                                ? _ccLime
                                                : Colors.white38,
                                          ),
                                          const SizedBox(width: 10),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  isWirelessOn
                                                      ? '退出 120Hz 无线副屏'
                                                      : '一键变身 120Hz 无线副屏',
                                                  style: TextStyle(
                                                    color: canToggleWireless
                                                        ? Colors.white
                                                        : Colors.white38,
                                                    fontSize: 12.5,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                                ),
                                                const SizedBox(height: 1),
                                                Text(
                                                  isWirelessOn
                                                      ? '当前副屏 ${wirelessCtrl.activeLabel(widget.peerId) ?? localSpec.label}，点击切回主屏并回收'
                                                      : '自动匹配本机 ${localSpec.label} 无黑边全屏扩展',
                                                  style: const TextStyle(
                                                    color: Colors.white60,
                                                    fontSize: 10.5,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 3,
                                            ),
                                            decoration: BoxDecoration(
                                              color: isWirelessOn
                                                  ? _ccLime
                                                  : const Color(0x26D8EB87),
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                            ),
                                            child: Text(
                                              isWirelessOn ? '运行中' : '开启',
                                              style: TextStyle(
                                                color: isWirelessOn
                                                    ? _ccBg
                                                    : _ccLime,
                                                fontSize: 10.5,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                ],
                                Wrap(
                              spacing: 7,
                              runSpacing: 7,
                              children: [
                                if (curDisplays.length > 1) ...[
                                  _pill(
                                    label: '全部屏幕',
                                    selected:
                                        curPi.currentDisplay == kAllDisplayValue,
                                    onTap: () {
                                      openMonitorInTheSameTab(
                                        kAllDisplayValue,
                                        widget.ffi,
                                        curPi,
                                      );
                                      widget.onClose();
                                    },
                                  ),
                                  for (var i = 0; i < curDisplays.length; i++)
                                    _pill(
                                      label: i == primaryIdx
                                          ? '主屏 (屏幕 ${i + 1})'
                                          : '屏幕 ${i + 1}',
                                      selected: curPi.currentDisplay == i,
                                      onTap: () {
                                        openMonitorInTheSameTab(
                                          i,
                                          widget.ffi,
                                          curPi,
                                        );
                                        widget.onClose();
                                      },
                                    ),
                                ],
                                if (curSupportsVdd) ...[
                                  _pill(
                                    label: '+ 新增虚拟屏',
                                    selected: false,
                                    enabled: !inPrivacy && curVddCount < 4,
                                    onTap: () {
                                      bind.sessionToggleVirtualDisplay(
                                        sessionId: _sessionId,
                                        index: 0,
                                        on: true,
                                      );
                                      showToast('正在新增虚拟显示器（1080p）...');
                                    },
                                  ),
                                  if (curVddCount > 0) ...[
                                    _pill(
                                      label: '- 移除1块',
                                      selected: false,
                                      enabled: !inPrivacy,
                                      onTap: () {
                                        if (curPi.currentDisplay != primaryIdx) {
                                          openMonitorInTheSameTab(
                                            primaryIdx,
                                            widget.ffi,
                                            curPi,
                                          );
                                        }
                                        bind.sessionToggleVirtualDisplay(
                                          sessionId: _sessionId,
                                          index: 0,
                                          on: false,
                                        );
                                        showToast('正在移除 1 块虚拟显示器...');
                                      },
                                    ),
                                    _pill(
                                      label: '清理虚拟屏',
                                      selected: false,
                                      enabled: !inPrivacy,
                                      onTap: () {
                                        if (curPi.currentDisplay != primaryIdx) {
                                          openMonitorInTheSameTab(
                                            primaryIdx,
                                            widget.ffi,
                                            curPi,
                                          );
                                        }
                                        WirelessDisplayController.instance
                                            .clearState(widget.peerId);
                                        bind.sessionToggleVirtualDisplay(
                                          sessionId: _sessionId,
                                          index: kAllVirtualDisplay,
                                          on: false,
                                        );
                                        showToast('正在清理全部虚拟显示器...');
                                      },
                                    ),
                                  ],
                                ],
                              ],
                                ),
                              ],
                            );
                          }),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 14),
                  _sectionLabel('帧率 (FPS)'),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 7,
                    runSpacing: 7,
                    children: _fpsOptions.map((fps) {
                      return _pill(
                        label: fps == 0 ? '自动' : '$fps FPS',
                        selected: _fps == fps,
                        onTap: () {
                          setState(() => _fps = fps);
                          bind.sessionSetCustomFps(
                            sessionId: _sessionId,
                            fps: fps,
                          );
                        },
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 14),
                  _sectionLabel('视频编码'),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 7,
                    runSpacing: 7,
                    children: [
                      _codecPill(
                        'auto',
                        widget.ffi.qualityMonitorModel.data.codecFormat != null
                            ? '自动 (${widget.ffi.qualityMonitorModel.data.codecFormat})'
                            : '自动 (H.265优先)',
                        true,
                      ),
                      _codecPill('h265', 'H.265',
                          widget.availableCodecs['h265'] == true),
                      _codecPill('h264', 'H.264',
                          widget.availableCodecs['h264'] == true),
                      _codecPill('vp9', 'VP9', true),
                      _codecPill(
                          'av1', 'AV1', widget.availableCodecs['av1'] == true),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _sectionLabel('画质'),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 7,
                              runSpacing: 7,
                              children: [
                                _qualityPill(
                                    kRemoteImageQualityBest, '原画 (不限速)'),
                                _qualityPill(
                                    kRemoteImageQualityBalanced, '均衡'),
                                _qualityPill(kRemoteImageQualityLow, '流畅'),
                                _pill(
                                  label: '真彩 4:4:4',
                                  selected: _i444,
                                  onTap: () async {
                                    final next = !_i444;
                                    await bind.sessionToggleOption(
                                      sessionId: _sessionId,
                                      value: kOptionI444,
                                    );
                                    if (next &&
                                        _codec != 'vp9' &&
                                        _codec != 'av1') {
                                      setState(() {
                                        _i444 = next;
                                        _codec = 'vp9';
                                      });
                                      await bind.sessionPeerOption(
                                        sessionId: _sessionId,
                                        name: kOptionCodecPreference,
                                        value: 'vp9',
                                      );
                                      showToast('已切换 VP9 4:4:4 真彩模式');
                                    } else {
                                      setState(() => _i444 = next);
                                      if (!next && _codec == 'vp9') {
                                        setState(() => _codec = 'auto');
                                        await bind.sessionPeerOption(
                                          sessionId: _sessionId,
                                          name: kOptionCodecPreference,
                                          value: 'auto',
                                        );
                                      }
                                    }
                                    bind.sessionChangePreferCodec(
                                      sessionId: _sessionId,
                                    );
                                  },
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _sectionLabel('画面比例'),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 7,
                              runSpacing: 7,
                              children: [
                                _viewStylePill(
                                    kRemoteViewStyleAdaptive, '自适应'),
                                _viewStylePill(kRemoteViewStyleOriginal, '原始'),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _actionTile({
    required IconData icon,
    required String label,
    bool active = false,
    bool danger = false,
    required VoidCallback onTap,
  }) {
    final bg = danger
        ? const Color(0x38FF4D4F)
        : (active ? const Color(0x55415C35) : const Color(0x16FFFFFF));
    final border = danger
        ? const Color(0xAAFF4D4F)
        : (active ? _ccLime : const Color(0x22FFFFFF));
    final fg = danger
        ? const Color(0xFFFF8587)
        : (active ? _ccLime : Colors.white);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: border, width: active || danger ? 1.1 : 0.7),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: fg, size: 20),
            const SizedBox(height: 5),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: active || danger ? fg : Colors.white.withOpacity(0.9),
                fontSize: 11.5,
                fontWeight: active || danger ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionLabel(String text) {
    return Text(
      text,
      style: const TextStyle(
        color: Colors.white60,
        fontSize: 11.5,
        fontWeight: FontWeight.w600,
      ),
    );
  }

  Widget _pill({
    required String label,
    required bool selected,
    bool enabled = true,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      child: Opacity(
        opacity: enabled ? 1.0 : 0.35,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? _ccAccent : const Color(0x18FFFFFF),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: selected ? _ccLime : const Color(0x26FFFFFF),
              width: selected ? 1.0 : 0.7,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? _ccLime : Colors.white.withOpacity(0.9),
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }

  Widget _codecPill(String value, String label, bool available) {
    return _pill(
      label: label,
      selected: _codec == value,
      enabled: available,
      onTap: () async {
        setState(() => _codec = value);
        await bind.sessionPeerOption(
          sessionId: _sessionId,
          name: kOptionCodecPreference,
          value: value,
        );
        bind.sessionChangePreferCodec(sessionId: _sessionId);
      },
    );
  }

  Widget _qualityPill(String value, String label) {
    return _pill(
      label: label,
      selected: _quality == value,
      onTap: () async {
        setState(() => _quality = value);
        await bind.sessionSetImageQuality(
          sessionId: _sessionId,
          value: value,
        );
      },
    );
  }

  Widget _viewStylePill(String value, String label) {
    return _pill(
      label: label,
      selected: _viewStyle == value,
      onTap: () async {
        setState(() => _viewStyle = value);
        await bind.sessionSetViewStyle(
          sessionId: _sessionId,
          value: value,
        );
        widget.ffi.canvasModel.updateViewStyle();
      },
    );
  }
}
