import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/watchdog_sheet.dart';
import 'package:flutter_hbb/common/wireless_display_mode.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

class UuFloatingHud extends StatefulWidget {
  final FFI ffi;
  final String peerId;
  final bool virtualKeyboardOpen;
  final bool virtualGamepadOpen;
  final VoidCallback onToggleVirtualKeyboard;
  final VoidCallback onShowVirtualGamepad;
  final VoidCallback onDisconnect;

  const UuFloatingHud({
    super.key,
    required this.ffi,
    required this.peerId,
    required this.virtualKeyboardOpen,
    required this.virtualGamepadOpen,
    required this.onToggleVirtualKeyboard,
    required this.onShowVirtualGamepad,
    required this.onDisconnect,
  });

  @override
  State<UuFloatingHud> createState() => _UuFloatingHudState();
}

class _UuFloatingHudState extends State<UuFloatingHud> {
  static const double _ballSize = 42.0;
  double? _dx;
  double? _dy;
  bool _dragging = false;

  void _ensureInit(Size size) {
    _dx ??= size.width - _ballSize - 8;
    _dy ??= (size.height * 0.28).clamp(16.0, size.height - _ballSize - 16);
  }

  void _snapToEdge(Size size) {
    final x = _dx ?? 8;
    final y = (_dy ?? 60).clamp(12.0, (size.height - _ballSize - 12).clamp(12.0, size.height));
    final snapRight = x + _ballSize / 2 >= size.width / 2;
    setState(() {
      _dragging = false;
      _dx = snapRight ? size.width - _ballSize - 6 : 6;
      _dy = y;
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        _ensureInit(size);
        final left = (_dx ?? 8).clamp(4.0, (size.width - _ballSize - 4).clamp(4.0, size.width));
        final top = (_dy ?? 60).clamp(4.0, (size.height - _ballSize - 4).clamp(4.0, size.height));

        return Stack(
          children: [
            AnimatedPositioned(
              duration: _dragging ? Duration.zero : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              left: left,
              top: top,
              child: GestureDetector(
                onPanStart: (_) => setState(() => _dragging = true),
                onPanUpdate: (details) {
                  setState(() {
                    _dx = (left + details.delta.dx)
                        .clamp(4.0, (size.width - _ballSize - 4).clamp(4.0, size.width));
                    _dy = (top + details.delta.dy)
                        .clamp(4.0, (size.height - _ballSize - 4).clamp(4.0, size.height));
                  });
                },
                onPanEnd: (_) => _snapToEdge(size),
                onTap: () {
                  HapticFeedback.lightImpact();
                  _openControlCenter(context);
                },
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 180),
                  opacity: _dragging ? 0.96 : 0.74,
                  child: Container(
                    width: _ballSize,
                    height: _ballSize,
                    decoration: BoxDecoration(
                      color: const Color(0xE6252D29),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: MyTheme.workspaceLime,
                        width: 1.6,
                      ),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x55000000),
                          blurRadius: 8,
                          offset: Offset(0, 2),
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.tune_rounded,
                      color: Colors.white,
                      size: 20,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _openControlCenter(BuildContext context) async {
    final sessionId = widget.ffi.sessionId;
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
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) {
        return _UuControlCenterSheet(
          ffi: widget.ffi,
          peerId: widget.peerId,
          initialFps: int.tryParse(storedFps ?? '') ?? 0,
          initialCodec: storedCodec.isEmpty ? 'auto' : storedCodec,
          initialQuality: storedQuality,
          initialViewStyle: storedViewStyle,
          availableCodecs: availableCodecs,
          virtualKeyboardOpen: widget.virtualKeyboardOpen,
          virtualGamepadOpen: widget.virtualGamepadOpen,
          onToggleVirtualKeyboard: () {
            Navigator.of(sheetCtx).pop();
            widget.onToggleVirtualKeyboard();
          },
          onShowVirtualGamepad: () {
            Navigator.of(sheetCtx).pop();
            widget.onShowVirtualGamepad();
          },
          onDisconnect: () {
            Navigator.of(sheetCtx).pop();
            widget.onDisconnect();
          },
        );
      },
    );
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    Future.delayed(const Duration(milliseconds: 120), () {
      widget.ffi.canvasModel.updateViewStyle();
    });
  }
}

class _UuControlCenterSheet extends StatefulWidget {
  final FFI ffi;
  final String peerId;
  final int initialFps;
  final String initialCodec;
  final String initialQuality;
  final String initialViewStyle;
  final Map<String, bool> availableCodecs;
  final bool virtualKeyboardOpen;
  final bool virtualGamepadOpen;
  final VoidCallback onToggleVirtualKeyboard;
  final VoidCallback onShowVirtualGamepad;
  final VoidCallback onDisconnect;

  const _UuControlCenterSheet({
    required this.ffi,
    required this.peerId,
    required this.initialFps,
    required this.initialCodec,
    required this.initialQuality,
    required this.initialViewStyle,
    required this.availableCodecs,
    required this.virtualKeyboardOpen,
    required this.virtualGamepadOpen,
    required this.onToggleVirtualKeyboard,
    required this.onShowVirtualGamepad,
    required this.onDisconnect,
  });

  @override
  State<_UuControlCenterSheet> createState() => _UuControlCenterSheetState();
}

class _UuControlCenterSheetState extends State<_UuControlCenterSheet> {
  static const List<int> _fpsOptions = [0, 30, 60, 90, 120, 144, 240];

  late int _fps;
  late String _codec;
  late String _quality;
  late String _viewStyle;
  late bool _audioDisabled;
  late bool _showQualityMonitor;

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
  }

  void _sendShortcut(
    String vk, {
    bool ctrl = false,
    bool alt = false,
    bool shift = false,
    bool win = false,
  }) {
    HapticFeedback.lightImpact();
    bind.sessionInputKey(
      sessionId: _sessionId,
      name: vk,
      down: false,
      press: true,
      alt: alt,
      ctrl: ctrl,
      shift: shift,
      command: win,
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
    final media = MediaQuery.of(context);
    final isLandscape = media.size.width > media.size.height;
    final pi = widget.ffi.ffiModel.pi;
    final peerTitle = pi.hostname.isNotEmpty ? pi.hostname : widget.peerId;
    final maxHeight = media.size.height * (isLandscape ? 0.86 : 0.72);
    final privacyModeState = PrivacyModeState.find(widget.peerId);

    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: const BoxDecoration(
        color: Color(0xF2151A21),
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        border: Border(
          top: BorderSide(color: Color(0x33FFFFFF), width: 0.8),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 12, 8),
              child: Row(
                children: [
                  const Icon(Icons.desktop_windows_rounded,
                      color: Color(0xFF60A5FA), size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      peerTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: widget.onDisconnect,
                    style: TextButton.styleFrom(
                      foregroundColor: const Color(0xFFFF6B6B),
                      backgroundColor: const Color(0x26FF4D4F),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    icon: const Icon(Icons.power_settings_new_rounded, size: 15),
                    label: const Text('断开', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Color(0x1FFFFFFF)),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildQuickActionGrid(isLandscape),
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
                                              Navigator.of(context).pop();
                                            }
                                          : null,
                                      borderRadius: BorderRadius.circular(11),
                                      child: Container(
                                        width: double.infinity,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 10,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isWirelessOn
                                              ? const Color(0x2938BDF8)
                                              : const Color(0xFF1B2330),
                                          borderRadius:
                                              BorderRadius.circular(11),
                                          border: Border.all(
                                            color: isWirelessOn
                                                ? const Color(0xFF38BDF8)
                                                : const Color(0x4D38BDF8),
                                          ),
                                        ),
                                        child: Row(
                                          children: [
                                            Icon(
                                              isWirelessOn
                                                  ? Icons.cast_connected_rounded
                                                  : Icons.add_to_queue_rounded,
                                              size: 19,
                                              color: canToggleWireless
                                                  ? const Color(0xFF38BDF8)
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
                                                        : '把本机作为 120Hz 无线副屏',
                                                    style: TextStyle(
                                                      color: canToggleWireless
                                                          ? Colors.white
                                                          : Colors.white38,
                                                      fontSize: 13,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 1),
                                                  Text(
                                                    isWirelessOn
                                                        ? '当前 ${wirelessCtrl.activeLabel(widget.peerId) ?? localSpec.label}，点击切回主屏并回收'
                                                        : '自动匹配本机 ${localSpec.label} 无黑边扩展',
                                                    style: const TextStyle(
                                                      color: Colors.white60,
                                                      fontSize: 11,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 9,
                                                vertical: 3,
                                              ),
                                              decoration: BoxDecoration(
                                                color: isWirelessOn
                                                    ? const Color(0xFF38BDF8)
                                                    : const Color(0x2938BDF8),
                                                borderRadius:
                                                    BorderRadius.circular(999),
                                              ),
                                              child: Text(
                                                isWirelessOn ? '运行中' : '开启',
                                                style: TextStyle(
                                                  color: isWirelessOn
                                                      ? const Color(0xFF0E131A)
                                                      : const Color(0xFF38BDF8),
                                                  fontSize: 11,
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
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  if (curDisplays.length > 1) ...[
                                    _pill(
                                      label: '全部屏幕',
                                      selected: curPi.currentDisplay ==
                                          kAllDisplayValue,
                                      onTap: () {
                                        openMonitorInTheSameTab(
                                          kAllDisplayValue,
                                          widget.ffi,
                                          curPi,
                                        );
                                        Navigator.of(context).pop();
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
                                          Navigator.of(context).pop();
                                        },
                                      ),
                                  ],
                                  if (curSupportsVdd) ...[
                                    _pill(
                                      label: '+ 新增虚拟屏',
                                      selected: false,
                                      onTap: (!inPrivacy && curVddCount < 4)
                                          ? () {
                                              bind.sessionToggleVirtualDisplay(
                                                sessionId: _sessionId,
                                                index: 0,
                                                on: true,
                                              );
                                              showToast('正在新增虚拟显示器（1080p）...');
                                            }
                                          : null,
                                    ),
                                    if (curVddCount > 0)
                                      _pill(
                                        label: '清理虚拟屏',
                                        selected: false,
                                        onTap: !inPrivacy
                                            ? () {
                                                if (curPi.currentDisplay !=
                                                    primaryIdx) {
                                                  openMonitorInTheSameTab(
                                                    primaryIdx,
                                                    widget.ffi,
                                                    curPi,
                                                  );
                                                }
                                                WirelessDisplayController
                                                    .instance
                                                    .clearState(widget.peerId);
                                                bind.sessionToggleVirtualDisplay(
                                                  sessionId: _sessionId,
                                                  index: kAllVirtualDisplay,
                                                  on: false,
                                                );
                                                showToast('正在清理全部虚拟显示器...');
                                              }
                                            : null,
                                      ),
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
                        _codecPill(
                            'h265', 'H.265', widget.availableCodecs['h265'] == true),
                        _codecPill(
                            'h264', 'H.264', widget.availableCodecs['h264'] == true),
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
                                  _qualityPill(kRemoteImageQualityBest, '原画 (不限速)'),
                                  _qualityPill(
                                      kRemoteImageQualityBalanced, '均衡'),
                                  _qualityPill(kRemoteImageQualityLow, '流畅'),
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
                                  _viewStylePill(
                                      kRemoteViewStyleStretch, '铺满'),
                                  _viewStylePill(
                                      kRemoteViewStyleOriginal, '原始'),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    _sectionLabel('一键快捷键'),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 7,
                      runSpacing: 7,
                      children: [
                        _shortcutBtn('Ctrl+C',
                            () => _sendShortcut('VK_C', ctrl: true)),
                        _shortcutBtn('Ctrl+V',
                            () => _sendShortcut('VK_V', ctrl: true)),
                        _shortcutBtn('Ctrl+Z',
                            () => _sendShortcut('VK_Z', ctrl: true)),
                        _shortcutBtn('Alt+Tab',
                            () => _sendShortcut('VK_TAB', alt: true)),
                        _shortcutBtn('Win+D',
                            () => _sendShortcut('VK_D', win: true)),
                        _shortcutBtn('Alt+F4',
                            () => _sendShortcut('VK_F4', alt: true)),
                        _shortcutBtn(
                            '任务管理器',
                            () => _sendShortcut('VK_ESCAPE',
                                ctrl: true, shift: true)),
                        _shortcutBtn('Ctrl+Alt+Del',
                            () => _sendShortcut('CTRL_ALT_DEL')),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuickActionGrid(bool isLandscape) {
    final canKeyboard =
        !widget.ffi.ffiModel.viewOnly && widget.ffi.ffiModel.keyboard;
    final pi = widget.ffi.ffiModel.pi;
    final privacyModeState = PrivacyModeState.find(widget.peerId);
    final privacyImplKey = _preferredPrivacyImplKey(pi);
    final canPrivacyMode = !widget.ffi.ffiModel.viewOnly &&
        privacyImplKey != null &&
        (widget.ffi.ffiModel.permissions['privacy_mode'] != false ||
            privacyModeState.isNotEmpty);
    return Obx(() {
      final isPrivacyOn = privacyModeState.isNotEmpty;
      final items = <Widget>[
      if (canKeyboard)
        _actionTile(
          icon: Icons.keyboard_alt_rounded,
          label: widget.virtualKeyboardOpen ? '隐藏电脑键盘' : '电脑键盘',
          active: widget.virtualKeyboardOpen,
          onTap: widget.onToggleVirtualKeyboard,
        ),
      if (canKeyboard && !widget.ffi.ffiModel.isPeerAndroid)
        _actionTile(
          icon: Icons.mouse_rounded,
          label: widget.ffi.ffiModel.virtualMouseMode.showVirtualMouse
              ? '隐藏虚拟鼠标'
              : '虚拟鼠标',
          active: widget.ffi.ffiModel.virtualMouseMode.showVirtualMouse,
          onTap: () async {
            await widget.ffi.ffiModel.virtualMouseMode.toggleVirtualMouse();
            if (mounted && ModalRoute.of(context)?.isCurrent == true) {
              Navigator.of(context).pop();
            }
          },
        ),
      if (canPrivacyMode)
        _actionTile(
          icon: isPrivacyOn
              ? Icons.visibility_off_rounded
              : Icons.privacy_tip_outlined,
          label: isPrivacyOn ? '关闭隐私屏' : '隐私屏',
          active: isPrivacyOn,
          onTap: () {
            final turningOn = !isPrivacyOn;
            final key = turningOn ? privacyImplKey : privacyModeState.value;
            bind.sessionTogglePrivacyMode(
              sessionId: _sessionId,
              implKey: key,
              on: turningOn,
            );
            showToast(turningOn
                ? '正在开启隐私屏（被控端黑屏并锁定本地键鼠）'
                : '正在关闭隐私屏...');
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
        label: _showQualityMonitor ? '关闭监控' : '显示监控',
        active: _showQualityMonitor,
        onTap: () async {
          await bind.sessionToggleOption(
            sessionId: _sessionId,
            value: 'show-quality-monitor',
          );
          widget.ffi.qualityMonitorModel.checkShowQualityMonitor(_sessionId);
          setState(() => _showQualityMonitor = !_showQualityMonitor);
        },
      ),
      if (pi.platform == kPeerPlatformWindows)
        _actionTile(
          icon: Icons.radar_rounded,
          label: '智能盯屏',
          active: false,
          onTap: () {
            final peerTitle =
                pi.hostname.isNotEmpty ? pi.hostname : widget.peerId;
            Navigator.of(context).pop();
            showWatchdogSheet(
              context,
              deviceId: widget.peerId,
              deviceName: peerTitle,
              restoreDisableSoftKeyboard: !widget.virtualKeyboardOpen,
            );
          },
        ),
      if (canKeyboard && widget.ffi.ffiModel.pi.features.virtualGamepad)
        _actionTile(
          icon: Icons.sports_esports_rounded,
          label: widget.virtualGamepadOpen ? '关闭手柄' : '虚拟手柄',
          active: widget.virtualGamepadOpen,
          onTap: widget.onShowVirtualGamepad,
        ),
    ];

    final crossAxisCount = isLandscape ? items.length.clamp(1, 6) : 3;
    return GridView.count(
      crossAxisCount: crossAxisCount,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 8,
      crossAxisSpacing: 8,
      childAspectRatio: isLandscape ? 1.55 : 1.25,
      children: items,
    );
    });
  }

  Widget _actionTile({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        decoration: BoxDecoration(
          color: active ? const Color(0x55415C35) : const Color(0x18FFFFFF),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: active ? MyTheme.workspaceLime : const Color(0x1EFFFFFF),
            width: 0.9,
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 20,
              color: active ? MyTheme.workspaceLime : Colors.white,
            ),
            const SizedBox(height: 5),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: active ? Colors.white : Colors.white70,
                fontSize: 11,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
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
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
    );
  }

  Widget _pill({
    required String label,
    required bool selected,
    required VoidCallback? onTap,
  }) {
    final disabled = onTap == null;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? MyTheme.accent
              : (disabled ? const Color(0x0DFFFFFF) : const Color(0x1CFFFFFF)),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected
                ? MyTheme.workspaceLime
                : const Color(0x22FFFFFF),
            width: 0.8,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: disabled
                ? Colors.white30
                : (selected ? MyTheme.workspaceLime : Colors.white70),
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  Widget _codecPill(String value, String label, bool enabled) {
    return _pill(
      label: label,
      selected: _codec == value,
      onTap: enabled
          ? () async {
              setState(() => _codec = value);
              await bind.sessionPeerOption(
                sessionId: _sessionId,
                name: kOptionCodecPreference,
                value: value,
              );
              bind.sessionChangePreferCodec(sessionId: _sessionId);
            }
          : null,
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

  Widget _shortcutBtn(String label, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0x1EFFFFFF),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: const Color(0x28FFFFFF), width: 0.7),
        ),
        child: Text(
          label,
          style: const TextStyle(color: Colors.white, fontSize: 12),
        ),
      ),
    );
  }
}
