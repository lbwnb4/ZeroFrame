import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

enum _UuKeyboardTab { qwerty, fn, numpad }

enum _ModKind { ctrl, win, alt, shift }

const _kbBg = MyTheme.workspaceInk;
const _kbAccent = MyTheme.accent;
const _kbLime = MyTheme.workspaceLime;

class UuVirtualKeyboard extends StatefulWidget {
  final FFI ffi;
  final VoidCallback onClose;
  final bool dockTop;
  final VoidCallback? onToggleDock;

  const UuVirtualKeyboard({
    super.key,
    required this.ffi,
    required this.onClose,
    this.dockTop = false,
    this.onToggleDock,
  });

  @override
  State<UuVirtualKeyboard> createState() => _UuVirtualKeyboardState();
}

class _UuVirtualKeyboardState extends State<UuVirtualKeyboard> {
  _UuKeyboardTab _tab = _UuKeyboardTab.qwerty;
  // 0: high-transparent (0.30), 1: semi-transparent (0.54), 2: solid (0.92)
  int _opacityMode = 1;
  bool _capsLock = false;
  bool _composeMode = false;
  bool _savedDockTopBeforeCompose = false;
  String _typedPreview = '';
  final TextEditingController _composeController = TextEditingController();
  final FocusNode _composeFocusNode = FocusNode();

  final Set<_ModKind> _heldMods = {};
  final Set<_ModKind> _lockedMods = {};
  final Set<_ModKind> _sentDownMods = {};
  final Set<_ModKind> _usedInCombo = {};

  bool get _isMacPeer => widget.ffi.ffiModel.pi.platform == kPeerPlatformMacOS;

  bool _isModActive(_ModKind kind) =>
      _heldMods.contains(kind) || _lockedMods.contains(kind);

  bool get _shift => _isModActive(_ModKind.shift);

  bool get _hasNonShiftMod =>
      _isModActive(_ModKind.ctrl) ||
      _isModActive(_ModKind.alt) ||
      _isModActive(_ModKind.win);

  double get _bgOpacity => switch (_opacityMode) {
        0 => 0.30,
        1 => 0.54,
        _ => 0.92,
      };

  String get _opacityLabel => switch (_opacityMode) {
        0 => '高透',
        1 => '半透',
        _ => '实色',
      };

  int _modHid(_ModKind kind) {
    switch (kind) {
      case _ModKind.ctrl:
        return 0xE0; // Left Control
      case _ModKind.shift:
        return 0xE1; // Left Shift
      case _ModKind.alt:
        return 0xE2; // Left Alt
      case _ModKind.win:
        return 0xE3; // Left GUI / Win / Cmd
    }
  }

  @override
  void initState() {
    super.initState();
    _ensureMapKeyboardMode();
  }

  Future<void> _ensureMapKeyboardMode() async {
    final sid = widget.ffi.sessionId;
    if (bind.sessionIsKeyboardModeSupported(sessionId: sid, mode: kKeyMapMode)) {
      await bind.sessionSetKeyboardMode(sessionId: sid, value: kKeyMapMode);
      await widget.ffi.inputModel.updateKeyboardMode();
    }
  }

  @override
  void dispose() {
    if (_composeMode) {
      _composeFocusNode.unfocus();
      widget.ffi.invokeMethod("enable_soft_keyboard", false);
    }
    _composeController.dispose();
    _composeFocusNode.dispose();
    for (final mod in _sentDownMods.toList()) {
      _sendHid(_modHid(mod), false);
    }
    _sentDownMods.clear();
    super.dispose();
  }

  void _enterComposeMode() {
    if (_composeMode) return;
    _savedDockTopBeforeCompose = widget.dockTop;
    if (!widget.dockTop) {
      widget.onToggleDock?.call();
    }
    widget.ffi.invokeMethod("enable_soft_keyboard", true);
    setState(() => _composeMode = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _composeMode) {
        _composeFocusNode.requestFocus();
      }
    });
  }

  void _exitComposeMode({bool restoreDock = true}) {
    if (!_composeMode) return;
    _composeFocusNode.unfocus();
    widget.ffi.invokeMethod("enable_soft_keyboard", false);
    setState(() => _composeMode = false);
    if (restoreDock && widget.dockTop != _savedDockTopBeforeCompose) {
      widget.onToggleDock?.call();
    }
  }

  void _sendComposedText({bool withEnter = false}) {
    final text = _composeController.text;
    if (text.isNotEmpty && widget.ffi.ffiModel.keyboard) {
      bind.sessionInputString(sessionId: widget.ffi.sessionId, value: text);
      _composeController.clear();
      setState(() => _typedPreview = '');
    }
    if (withEnter && widget.ffi.ffiModel.keyboard) {
      _sendHid(0x28, true);
      _sendHid(0x28, false);
    }
  }

  void _recordPreviewForKey(int usbHid, String label) {
    if (_hasNonShiftMod) return;
    String? next;
    if (usbHid == 0x2A) {
      // Backspace
      if (_typedPreview.isNotEmpty) {
        next = _typedPreview.substring(0, _typedPreview.length - 1);
      }
    } else if (usbHid == 0x28 || usbHid == 0x58 || usbHid == 0x29 || usbHid == 0x2B) {
      // Enter / Esc / Tab clears preview buffer
      if (_typedPreview.isNotEmpty) {
        next = '';
      }
    } else if (usbHid == 0x2C) {
      next = '$_typedPreview ';
    } else if (label.length == 1) {
      next = '$_typedPreview$label';
    }
    if (next != null) {
      if (next.length > 48) {
        next = next.substring(next.length - 48);
      }
      setState(() => _typedPreview = next!);
    }
  }

  void _sendHid(int usbHid, bool down) {
    if (!widget.ffi.ffiModel.keyboard) return;
    bind.sessionHandleFlutterKeyEvent(
      sessionId: widget.ffi.sessionId,
      character: '',
      usbHid: usbHid,
      lockModes: 0,
      downOrUp: down,
    );
  }

  void _onModifierDown(_ModKind kind) {
    if (!widget.ffi.ffiModel.keyboard) return;
    HapticFeedback.selectionClick();
    if (_lockedMods.contains(kind)) {
      setState(() {
        _lockedMods.remove(kind);
        _heldMods.remove(kind);
        _usedInCombo.add(kind);
      });
      if (_sentDownMods.remove(kind)) {
        _sendHid(_modHid(kind), false);
      }
      return;
    }
    setState(() {
      _heldMods.add(kind);
      _usedInCombo.remove(kind);
    });
    if (_sentDownMods.add(kind)) {
      _sendHid(_modHid(kind), true);
    }
  }

  void _onModifierLongHold(_ModKind kind) {
    if (!widget.ffi.ffiModel.keyboard) return;
    if (!_heldMods.contains(kind) || _usedInCombo.contains(kind)) return;
    HapticFeedback.mediumImpact();
    setState(() {
      _lockedMods.add(kind);
    });
  }

  void _onModifierUp(_ModKind kind) {
    _heldMods.remove(kind);
    _usedInCombo.remove(kind);
    final isLocked = _lockedMods.contains(kind);
    if (mounted) setState(() {});
    if (!isLocked && _sentDownMods.remove(kind)) {
      _sendHid(_modHid(kind), false);
    }
  }

  void _releaseLockedModsAfterKey() {
    if (_heldMods.isNotEmpty) {
      _usedInCombo.addAll(_heldMods);
    }
    if (_lockedMods.isNotEmpty) {
      final toRelease = _lockedMods.toList();
      setState(() {
        _lockedMods.clear();
      });
      for (final mod in toRelease) {
        if (!_heldMods.contains(mod) && _sentDownMods.remove(mod)) {
          _sendHid(_modHid(mod), false);
        }
      }
    }
  }

  void _toggleCapsLock() {
    if (!widget.ffi.ffiModel.keyboard) return;
    HapticFeedback.selectionClick();
    setState(() => _capsLock = !_capsLock);
    _sendHid(0x39, true);
    _sendHid(0x39, false);
  }

  void _onHidKeyDown(int usbHid, {String label = ''}) {
    if (!widget.ffi.ffiModel.keyboard) return;
    HapticFeedback.selectionClick();
    if (_heldMods.isNotEmpty) {
      _usedInCombo.addAll(_heldMods);
    }
    _sendHid(usbHid, true);
    _recordPreviewForKey(usbHid, label);
  }

  void _onHidKeyRepeat(int usbHid, {String label = ''}) {
    if (!widget.ffi.ffiModel.keyboard) return;
    _sendHid(usbHid, false);
    _sendHid(usbHid, true);
    _recordPreviewForKey(usbHid, label);
  }

  void _onHidKeyUp(int usbHid) {
    if (!widget.ffi.ffiModel.keyboard) return;
    _sendHid(usbHid, false);
    _releaseLockedModsAfterKey();
  }

  void _sendHidCombo(
    int usbHid, {
    bool ctrl = false,
    bool alt = false,
    bool shift = false,
    bool win = false,
  }) {
    if (!widget.ffi.ffiModel.keyboard) return;
    HapticFeedback.lightImpact();
    final mods = <int>[
      if (ctrl) _modHid(_ModKind.ctrl),
      if (win) _modHid(_ModKind.win),
      if (alt) _modHid(_ModKind.alt),
      if (shift) _modHid(_ModKind.shift),
    ];
    for (final m in mods) {
      _sendHid(m, true);
    }
    _sendHid(usbHid, true);
    _sendHid(usbHid, false);
    for (final m in mods.reversed) {
      _sendHid(m, false);
    }
    _releaseLockedModsAfterKey();
  }

  void _sendSpecialLegacyKey(String vk) {
    if (!widget.ffi.ffiModel.keyboard) return;
    HapticFeedback.lightImpact();
    bind.sessionInputKey(
      sessionId: widget.ffi.sessionId,
      name: vk,
      down: false,
      press: true,
      alt: false,
      ctrl: false,
      shift: false,
      command: false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final isLandscape = media.size.width > media.size.height;
    final bgOpacity = _composeMode ? 0.92 : _bgOpacity;
    final keyHeight = isLandscape ? 30.0 : 38.0;
    final borderSide = const BorderSide(color: Color(0x45D8EB87), width: 0.9);

    return Material(
      color: Colors.transparent,
      child: Container(
        decoration: BoxDecoration(
          color: _kbBg.withOpacity(bgOpacity),
          border: widget.dockTop
              ? Border(bottom: borderSide)
              : Border(top: borderSide),
        ),
        padding: EdgeInsets.only(
          left: 6,
          right: 6,
          top: widget.dockTop
              ? (media.padding.top > 0 ? media.padding.top + 4 : 6)
              : 4,
          bottom: widget.dockTop
              ? 6
              : (media.padding.bottom > 0 ? media.padding.bottom : 5),
        ),
        child: _composeMode
            ? _buildComposeBar()
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildTopBar(),
                  if (_typedPreview.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    _buildPreviewStrip(),
                  ],
                  const SizedBox(height: 3),
                  if (_tab == _UuKeyboardTab.qwerty) _buildQwerty(keyHeight),
                  if (_tab == _UuKeyboardTab.fn) _buildFnPad(keyHeight),
                  if (_tab == _UuKeyboardTab.numpad) _buildNumpad(keyHeight),
                ],
              ),
      ),
    );
  }

  Widget _buildPreviewStrip() {
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: const Color(0xAA0E1411),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: _kbLime.withOpacity(0.55), width: 0.7),
      ),
      child: Row(
        children: [
          const Text(
            '输入预览',
            style: TextStyle(
              color: _kbLime,
              fontSize: 10,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '$_typedPreview▍',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.3,
              ),
            ),
          ),
          GestureDetector(
            onTap: () => setState(() => _typedPreview = ''),
            child: const Padding(
              padding: EdgeInsets.only(left: 6),
              child: Icon(Icons.close_rounded, size: 14, color: Colors.white70),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildComposeBar() {
    return Row(
      children: [
        GestureDetector(
          onTap: _exitComposeMode,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0x28FFFFFF),
              borderRadius: BorderRadius.circular(6),
            ),
            child: const Text(
              '电脑键盘',
              style: TextStyle(color: Colors.white, fontSize: 11.5),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: SizedBox(
            height: 36,
            child: TextField(
              controller: _composeController,
              focusNode: _composeFocusNode,
              autofocus: true,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _sendComposedText(withEnter: true),
              decoration: InputDecoration(
                hintText: '输入中文/英文内容，看得清再发送到电脑…',
                hintStyle: const TextStyle(color: Colors.white54, fontSize: 12.5),
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                filled: true,
                fillColor: const Color(0x30FFFFFF),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(7),
                  borderSide: BorderSide(color: _kbLime.withOpacity(0.6)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(7),
                  borderSide: const BorderSide(color: Color(0x40FFFFFF)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(7),
                  borderSide: const BorderSide(color: _kbLime, width: 1.0),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        GestureDetector(
          onTap: () => _sendComposedText(withEnter: false),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: _kbAccent,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: _kbLime, width: 0.8),
            ),
            child: const Text(
              '发送',
              style: TextStyle(
                color: _kbLime,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        GestureDetector(
          onTap: () => _sendComposedText(withEnter: true),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            decoration: BoxDecoration(
              color: const Color(0x30FFFFFF),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: const Color(0x45FFFFFF), width: 0.7),
            ),
            child: const Text(
              '发送↵',
              style: TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        _iconAction(
          icon: Icons.keyboard_hide_rounded,
          tooltip: '收起键盘',
          onTap: () {
            _exitComposeMode(restoreDock: false);
            widget.onClose();
          },
        ),
      ],
    );
  }

  Widget _buildTopBar() {
    return SizedBox(
      height: 28,
      child: Row(
        children: [
          _tabChip('电脑键盘', _UuKeyboardTab.qwerty),
          const SizedBox(width: 4),
          _tabChip('F1-F12', _UuKeyboardTab.fn),
          const SizedBox(width: 4),
          _tabChip('小键盘', _UuKeyboardTab.numpad),
          const SizedBox(width: 4),
          _quickChip('中文/明文', _enterComposeMode, highlight: true),
          if (_lockedMods.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(right: 6),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                color: _kbLime.withOpacity(0.22),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: _kbLime, width: 0.8),
              ),
              child: const Text(
                '组合锁定',
                style: TextStyle(
                  color: _kbLime,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _quickChip('Win', () => _sendHidCombo(0xE3)),
                  _quickChip('复制', () => _sendHidCombo(0x06, ctrl: true)),
                  _quickChip('粘贴', () => _sendHidCombo(0x19, ctrl: true)),
                  _quickChip('撤销', () => _sendHidCombo(0x1D, ctrl: true)),
                  _quickChip('切屏', () => _sendHidCombo(0x2B, alt: true)),
                  _quickChip('桌面', () => _sendHidCombo(0x07, win: true)),
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          if (widget.onToggleDock != null) ...[
            _iconAction(
              icon: widget.dockTop
                  ? Icons.vertical_align_bottom_rounded
                  : Icons.vertical_align_top_rounded,
              tooltip: widget.dockTop ? '移到底部' : '移到顶部（防遮挡输入框）',
              onTap: widget.onToggleDock!,
            ),
            const SizedBox(width: 4),
          ],
          GestureDetector(
            onTap: () => setState(() => _opacityMode = (_opacityMode + 1) % 3),
            child: Container(
              height: 26,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: const Color(0x28FFFFFF),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: const Color(0x30FFFFFF), width: 0.6),
              ),
              child: Text(
                _opacityLabel,
                style: const TextStyle(color: Colors.white, fontSize: 10.5),
              ),
            ),
          ),
          const SizedBox(width: 4),
          _iconAction(
            icon: Icons.keyboard_hide_rounded,
            tooltip: '收起键盘',
            onTap: widget.onClose,
          ),
        ],
      ),
    );
  }

  Widget _tabChip(String label, _UuKeyboardTab tab) {
    final active = _tab == tab;
    return GestureDetector(
      onTap: () => setState(() => _tab = tab),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: active ? _kbAccent : const Color(0x22FFFFFF),
          borderRadius: BorderRadius.circular(6),
          border: active ? Border.all(color: _kbLime, width: 0.7) : null,
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? _kbLime : Colors.white70,
            fontSize: 11,
            fontWeight: active ? FontWeight.w700 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  Widget _quickChip(String label, VoidCallback onTap, {bool highlight = false}) {
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
          decoration: BoxDecoration(
            color: highlight ? _kbAccent.withOpacity(0.75) : const Color(0x20FFFFFF),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: highlight ? _kbLime : const Color(0x28FFFFFF),
              width: highlight ? 0.8 : 0.6,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: highlight ? _kbLime : Colors.white,
              fontSize: 11,
              fontWeight: highlight ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }

  Widget _iconAction({
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: const Color(0x24FFFFFF),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Icon(icon, size: 16, color: Colors.white),
        ),
      ),
    );
  }

  Widget _buildQwerty(double h) {
    final upper = _shift != _capsLock;
    String ch(String s) => upper ? s.toUpperCase() : s.toLowerCase();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _keyRow(h, [
          _hidKey('Esc', 0x29, flex: 12, accent: true),
          _hidKey(_shift ? '!' : '1', 0x1E),
          _hidKey(_shift ? '@' : '2', 0x1F),
          _hidKey(_shift ? '#' : '3', 0x20),
          _hidKey(_shift ? '\$' : '4', 0x21),
          _hidKey(_shift ? '%' : '5', 0x22),
          _hidKey(_shift ? '^' : '6', 0x23),
          _hidKey(_shift ? '&' : '7', 0x24),
          _hidKey(_shift ? '*' : '8', 0x25),
          _hidKey(_shift ? '(' : '9', 0x26),
          _hidKey(_shift ? ')' : '0', 0x27),
          _hidKey(_shift ? '_' : '-', 0x2D),
          _hidKey(_shift ? '+' : '=', 0x2E),
          _hidKey('⌫', 0x2A, flex: 15, accent: true, autoRepeat: true),
        ]),
        const SizedBox(height: 3),
        _keyRow(h, [
          _hidKey('Tab', 0x2B, flex: 13, accent: true),
          _hidKey(ch('q'), 0x14),
          _hidKey(ch('w'), 0x1A),
          _hidKey(ch('e'), 0x08),
          _hidKey(ch('r'), 0x15),
          _hidKey(ch('t'), 0x17),
          _hidKey(ch('y'), 0x1C),
          _hidKey(ch('u'), 0x18),
          _hidKey(ch('i'), 0x0C),
          _hidKey(ch('o'), 0x12),
          _hidKey(ch('p'), 0x13),
          _hidKey(_shift ? '{' : '[', 0x2F),
          _hidKey(_shift ? '}' : ']', 0x30),
          _hidKey(_shift ? '|' : '\\', 0x31, flex: 12),
        ]),
        const SizedBox(height: 3),
        _keyRow(h, [
          _actionKey(
            'Caps',
            active: _capsLock,
            flex: 15,
            onTap: _toggleCapsLock,
          ),
          _hidKey(ch('a'), 0x04),
          _hidKey(ch('s'), 0x16),
          _hidKey(ch('d'), 0x07),
          _hidKey(ch('f'), 0x09),
          _hidKey(ch('g'), 0x0A),
          _hidKey(ch('h'), 0x0B),
          _hidKey(ch('j'), 0x0D),
          _hidKey(ch('k'), 0x0E),
          _hidKey(ch('l'), 0x0F),
          _hidKey(_shift ? ':' : ';', 0x33),
          _hidKey(_shift ? '"' : "'", 0x34),
          _hidKey('Enter', 0x28, flex: 18, accent: true),
        ]),
        const SizedBox(height: 3),
        _keyRow(h, [
          _modKey('Shift', _ModKind.shift, flex: 17),
          _hidKey(ch('z'), 0x1D),
          _hidKey(ch('x'), 0x1B),
          _hidKey(ch('c'), 0x06),
          _hidKey(ch('v'), 0x19),
          _hidKey(ch('b'), 0x05),
          _hidKey(ch('n'), 0x11),
          _hidKey(ch('m'), 0x10),
          _hidKey(_shift ? '<' : ',', 0x36),
          _hidKey(_shift ? '>' : '.', 0x37),
          _hidKey(_shift ? '?' : '/', 0x38),
          _hidKey('↑', 0x52, accent: true, autoRepeat: true),
          _hidKey('Del', 0x4C, flex: 13, accent: true, autoRepeat: true),
        ]),
        const SizedBox(height: 3),
        _keyRow(h, [
          _modKey('Ctrl', _ModKind.ctrl, flex: 14),
          _modKey(_isMacPeer ? 'Cmd' : 'Win', _ModKind.win, flex: 14),
          _modKey('Alt', _ModKind.alt, flex: 13),
          _hidKey('Space', 0x2C, flex: 51, autoRepeat: true),
          _hidKey('←', 0x50, flex: 12, accent: true, autoRepeat: true),
          _hidKey('↓', 0x51, flex: 12, accent: true, autoRepeat: true),
          _hidKey('→', 0x4F, flex: 12, accent: true, autoRepeat: true),
        ]),
      ],
    );
  }

  Widget _buildFnPad(double h) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _keyRow(h, [
          for (var i = 0; i < 6; i++) _hidKey('F${i + 1}', 0x3A + i),
        ]),
        const SizedBox(height: 4),
        _keyRow(h, [
          for (var i = 6; i < 12; i++) _hidKey('F${i + 1}', 0x3A + i),
        ]),
        const SizedBox(height: 4),
        _keyRow(h, [
          _hidKey('Esc', 0x29, accent: true),
          _hidKey('PrtSc', 0x46),
          _hidKey('Ins', 0x49),
          _hidKey('Del', 0x4C, autoRepeat: true),
          _hidKey('Home', 0x4A),
          _hidKey('End', 0x4D),
          _hidKey('PgUp', 0x4B, autoRepeat: true),
          _hidKey('PgDn', 0x4E, autoRepeat: true),
        ]),
        const SizedBox(height: 4),
        _keyRow(h, [
          _comboKey('开始菜单', () => _sendHidCombo(0xE3)),
          _comboKey('任务管理器',
              () => _sendHidCombo(0x29, ctrl: true, shift: true)),
          _comboKey('Alt+F4', () => _sendHidCombo(0x3D, alt: true)),
          _comboKey('资源管理器', () => _sendHidCombo(0x08, win: true)),
          _comboKey('多任务', () => _sendHidCombo(0x2B, win: true)),
          _comboKey('Ctrl+Alt+Del', () => _sendSpecialLegacyKey('CTRL_ALT_DEL')),
        ]),
      ],
    );
  }

  Widget _buildNumpad(double h) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _keyRow(h, [
          _hidKey('7', 0x5F),
          _hidKey('8', 0x60),
          _hidKey('9', 0x61),
          _hidKey('/', 0x54, accent: true),
          _hidKey('⌫', 0x2A, accent: true, autoRepeat: true),
        ]),
        const SizedBox(height: 4),
        _keyRow(h, [
          _hidKey('4', 0x5C),
          _hidKey('5', 0x5D),
          _hidKey('6', 0x5E),
          _hidKey('*', 0x55, accent: true),
          _hidKey('-', 0x56, accent: true),
        ]),
        const SizedBox(height: 4),
        _keyRow(h, [
          _hidKey('1', 0x59),
          _hidKey('2', 0x5A),
          _hidKey('3', 0x5B),
          _hidKey('+', 0x57, accent: true),
          _hidKey('↑', 0x52, accent: true, autoRepeat: true),
        ]),
        const SizedBox(height: 4),
        _keyRow(h, [
          _hidKey('0', 0x62, flex: 20),
          _hidKey('.', 0x63),
          _hidKey('Enter', 0x58, accent: true),
          _hidKey('←', 0x50, accent: true, autoRepeat: true),
          _hidKey('↓', 0x51, accent: true, autoRepeat: true),
          _hidKey('→', 0x4F, accent: true, autoRepeat: true),
        ]),
      ],
    );
  }

  Widget _keyRow(double height, List<Widget> children) {
    return SizedBox(
      height: height,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _hidKey(
    String label,
    int usbHid, {
    int flex = 10,
    bool accent = false,
    bool autoRepeat = false,
  }) {
    return Expanded(
      flex: flex,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1.5),
        child: _HoldKeyCap(
          label: label,
          accent: accent,
          highTransparent: _opacityMode == 0,
          autoRepeat: autoRepeat,
          onDown: () => _onHidKeyDown(usbHid, label: label),
          onRepeat: autoRepeat
              ? () => _onHidKeyRepeat(usbHid, label: label)
              : null,
          onUp: () => _onHidKeyUp(usbHid),
        ),
      ),
    );
  }

  Widget _modKey(String label, _ModKind kind, {int flex = 13}) {
    return Expanded(
      flex: flex,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1.5),
        child: _ModifierKeyCap(
          label: label,
          held: _heldMods.contains(kind),
          locked: _lockedMods.contains(kind),
          onDown: () => _onModifierDown(kind),
          onLongHold: () => _onModifierLongHold(kind),
          onUp: () => _onModifierUp(kind),
        ),
      ),
    );
  }

  Widget _actionKey(
    String label, {
    required bool active,
    required VoidCallback onTap,
    int flex = 12,
  }) {
    return Expanded(
      flex: flex,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1.5),
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active ? _kbAccent : const Color(0x36FFFFFF),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: active ? _kbLime : const Color(0x24FFFFFF),
                width: active ? 1.0 : 0.7,
              ),
            ),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.clip,
              style: TextStyle(
                color: active ? _kbLime : Colors.white,
                fontSize: 11,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _comboKey(String label, VoidCallback onTap) {
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _kbAccent.withOpacity(0.55),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: _kbLime.withOpacity(0.45), width: 0.8),
            ),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ModifierKeyCap extends StatefulWidget {
  final String label;
  final bool held;
  final bool locked;
  final VoidCallback onDown;
  final VoidCallback onLongHold;
  final VoidCallback onUp;

  const _ModifierKeyCap({
    required this.label,
    required this.held,
    required this.locked,
    required this.onDown,
    required this.onLongHold,
    required this.onUp,
  });

  @override
  State<_ModifierKeyCap> createState() => _ModifierKeyCapState();
}

class _ModifierKeyCapState extends State<_ModifierKeyCap> {
  Timer? _holdTimer;
  bool _pointerActive = false;

  @override
  void dispose() {
    _holdTimer?.cancel();
    super.dispose();
  }

  void _release() {
    _holdTimer?.cancel();
    _holdTimer = null;
    if (_pointerActive) {
      _pointerActive = false;
      widget.onUp();
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.held || widget.locked;
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) {
        if (_pointerActive) return;
        _pointerActive = true;
        widget.onDown();
        _holdTimer?.cancel();
        _holdTimer = Timer(const Duration(milliseconds: 350), () {
          if (_pointerActive) {
            widget.onLongHold();
          }
        });
      },
      onPointerUp: (_) => _release(),
      onPointerCancel: (_) => _release(),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: widget.locked
              ? _kbAccent
              : (widget.held
                  ? _kbAccent.withOpacity(0.85)
                  : const Color(0x38FFFFFF)),
          borderRadius: BorderRadius.circular(5),
          border: Border.all(
            color: widget.locked
                ? _kbLime
                : (active ? _kbLime.withOpacity(0.7) : const Color(0x26FFFFFF)),
            width: widget.locked ? 1.2 : 0.7,
          ),
        ),
        child: Text(
          widget.label,
          maxLines: 1,
          overflow: TextOverflow.clip,
          style: TextStyle(
            color: active ? _kbLime : Colors.white,
            fontSize: 11,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

class _HoldKeyCap extends StatefulWidget {
  final String label;
  final bool accent;
  final bool highTransparent;
  final bool autoRepeat;
  final VoidCallback onDown;
  final VoidCallback? onRepeat;
  final VoidCallback onUp;

  const _HoldKeyCap({
    required this.label,
    required this.accent,
    this.highTransparent = false,
    this.autoRepeat = false,
    required this.onDown,
    this.onRepeat,
    required this.onUp,
  });

  @override
  State<_HoldKeyCap> createState() => _HoldKeyCapState();
}

class _HoldKeyCapState extends State<_HoldKeyCap> {
  bool _pressed = false;
  Timer? _repeatDelayTimer;
  Timer? _repeatTimer;
  int _repeatTicks = 0;

  void _cancelRepeatTimers() {
    _repeatDelayTimer?.cancel();
    _repeatDelayTimer = null;
    _repeatTimer?.cancel();
    _repeatTimer = null;
    _repeatTicks = 0;
  }

  void _startAutoRepeat() {
    if (!widget.autoRepeat || widget.onRepeat == null) return;
    _cancelRepeatTimers();
    _repeatDelayTimer = Timer(const Duration(milliseconds: 360), () {
      if (!_pressed || !mounted) return;
      _scheduleRepeatTick(const Duration(milliseconds: 55));
    });
  }

  void _scheduleRepeatTick(Duration interval) {
    _repeatTimer?.cancel();
    _repeatTimer = Timer.periodic(interval, (_) {
      if (!_pressed || !mounted) {
        _cancelRepeatTimers();
        return;
      }
      _repeatTicks++;
      widget.onRepeat?.call();
      if (_repeatTicks == 10 && interval.inMilliseconds > 32) {
        _scheduleRepeatTick(const Duration(milliseconds: 32));
      }
    });
  }

  @override
  void dispose() {
    _cancelRepeatTimers();
    if (_pressed) {
      _pressed = false;
      widget.onUp();
    }
    super.dispose();
  }

  void _release() {
    _cancelRepeatTimers();
    if (!_pressed) return;
    setState(() => _pressed = false);
    widget.onUp();
  }

  @override
  Widget build(BuildContext context) {
    final baseColor = widget.highTransparent
        ? (widget.accent ? const Color(0x28FFFFFF) : const Color(0x1CFFFFFF))
        : (widget.accent ? const Color(0x38FFFFFF) : const Color(0x26FFFFFF));
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) {
        if (!_pressed) {
          setState(() => _pressed = true);
          widget.onDown();
          _startAutoRepeat();
        }
      },
      onPointerUp: (_) => _release(),
      onPointerCancel: (_) => _release(),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: _pressed ? _kbAccent : baseColor,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(
            color: _pressed
                ? _kbLime
                : (widget.highTransparent
                    ? const Color(0x3CFFFFFF)
                    : const Color(0x26FFFFFF)),
            width: 0.7,
          ),
        ),
        child: Text(
          widget.label,
          maxLines: 1,
          overflow: TextOverflow.clip,
          style: TextStyle(
            color: _pressed ? _kbLime : Colors.white,
            fontSize: widget.label.length > 2 ? 10.5 : 13,
            fontWeight: FontWeight.w600,
            shadows: const [
              Shadow(color: Color(0xCC000000), blurRadius: 2.5),
            ],
          ),
        ),
      ),
    );
  }
}
