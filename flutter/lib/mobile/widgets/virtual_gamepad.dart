import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// Legacy modal entry kept for non-Android callers; uses a transparent overlay route.
Future<void> showVirtualGamepad(BuildContext context, FFI ffi) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.transparent,
    pageBuilder: (ctx, _, __) => VirtualGamepadOverlay(
      ffi: ffi,
      onClose: () => Navigator.of(ctx).pop(),
    ),
  );
}

class VirtualGamepadOverlay extends StatefulWidget {
  const VirtualGamepadOverlay({
    super.key,
    required this.ffi,
    required this.onClose,
  });

  final FFI ffi;
  final VoidCallback onClose;

  @override
  State<VirtualGamepadOverlay> createState() => _VirtualGamepadOverlayState();
}

class _VirtualGamepadOverlayState extends State<VirtualGamepadOverlay> {
  static const List<double> _opacityLevels = [0.45, 0.72, 0.92];

  int _buttons = 0;
  int _leftTrigger = 0;
  int _rightTrigger = 0;
  Offset _left = Offset.zero;
  Offset _right = Offset.zero;
  int _opacityIdx = 1;
  late final Timer _heartbeat;
  late final AppLifecycleListener _lifecycle;
  String? _lastFrame;
  int _ticks = 0;

  double get _opacity => _opacityLevels[_opacityIdx];

  @override
  void initState() {
    super.initState();
    _heartbeat = Timer.periodic(const Duration(milliseconds: 33), (_) {
      _send(always: ++_ticks % 15 == 0);
    });
    _lifecycle = AppLifecycleListener(onInactive: _clearInput);
  }

  void _clearInput() {
    if (!mounted) return;
    setState(() {
      _buttons = _leftTrigger = _rightTrigger = 0;
      _left = _right = Offset.zero;
    });
    _send(always: true);
  }

  void _send({bool enabled = true, bool always = false}) {
    final frame = jsonEncode([
      enabled ? 1 : 0,
      _buttons,
      (_left.dx * 32767).round(),
      (-_left.dy * 32767).round(),
      (_right.dx * 32767).round(),
      (-_right.dy * 32767).round(),
      _leftTrigger,
      _rightTrigger,
    ]);
    if (!always && frame == _lastFrame) return;
    _lastFrame = frame;
    bind.sessionToggleOption(
      sessionId: widget.ffi.sessionId,
      value: 'virtual-gamepad:$frame',
    );
  }

  @override
  void dispose() {
    _heartbeat.cancel();
    _lifecycle.dispose();
    _send(enabled: false, always: true);
    super.dispose();
  }

  void _setButton(int mask, bool down) {
    if (down) HapticFeedback.selectionClick();
    setState(() => _buttons = down ? (_buttons | mask) : (_buttons & ~mask));
    _send();
  }

  void _setTrigger(bool left, bool down) {
    if (down) HapticFeedback.selectionClick();
    setState(() {
      if (left) {
        _leftTrigger = down ? 255 : 0;
      } else {
        _rightTrigger = down ? 255 : 0;
      }
    });
    _send();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final isLandscape = media.size.width > media.size.height;
    final pad = media.padding;
    final edgeH = (isLandscape ? 16.0 : 10.0);
    final stickSize = isLandscape ? 108.0 : 94.0;
    final dpadBtn = isLandscape ? 36.0 : 34.0;
    final faceBtn = isLandscape ? 44.0 : 40.0;

    return Material(
      type: MaterialType.transparency,
      child: Opacity(
        opacity: _opacity,
        child: Stack(
          children: [
            // Top-center compact utility strip (Back / Opacity / Start / Close)
            Positioned(
              top: pad.top + 6,
              left: 0,
              right: 0,
              child: Center(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xAA10151C),
                    borderRadius: BorderRadius.circular(18),
                    border:
                        Border.all(color: const Color(0x38FFFFFF), width: 0.8),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _miniHoldPill('Back', _buttons & 0x0020 != 0,
                          (d) => _setButton(0x0020, d)),
                      const SizedBox(width: 6),
                      _miniActionIcon(
                        Icons.opacity_rounded,
                        '切换透明度',
                        () => setState(() =>
                            _opacityIdx = (_opacityIdx + 1) % _opacityLevels.length),
                      ),
                      const SizedBox(width: 6),
                      _miniHoldPill('Start', _buttons & 0x0010 != 0,
                          (d) => _setButton(0x0010, d)),
                      const SizedBox(width: 6),
                      _miniActionIcon(
                        Icons.close_rounded,
                        '关闭手柄',
                        widget.onClose,
                        color: const Color(0xFFFF6B6B),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // Top-Left shoulders: LT + LB
            Positioned(
              top: pad.top + 10,
              left: pad.left + edgeH,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _shoulderBtn(
                    'LT',
                    _leftTrigger != 0,
                    (d) => _setTrigger(true, d),
                    width: 68,
                    height: 34,
                  ),
                  const SizedBox(height: 8),
                  _shoulderBtn(
                    'LB',
                    _buttons & 0x0100 != 0,
                    (d) => _setButton(0x0100, d),
                    width: 68,
                    height: 32,
                  ),
                ],
              ),
            ),

            // Top-Right shoulders: RT + RB
            Positioned(
              top: pad.top + 10,
              right: pad.right + edgeH,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  _shoulderBtn(
                    'RT',
                    _rightTrigger != 0,
                    (d) => _setTrigger(false, d),
                    width: 68,
                    height: 34,
                  ),
                  const SizedBox(height: 8),
                  _shoulderBtn(
                    'RB',
                    _buttons & 0x0200 != 0,
                    (d) => _setButton(0x0200, d),
                    width: 68,
                    height: 32,
                  ),
                ],
              ),
            ),

            // Bottom-Left: Left Analog Stick (LS) + L3
            Positioned(
              left: pad.left + edgeH,
              bottom: pad.bottom + (isLandscape ? 20 : 120),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _MultiTouchStick(
                    size: stickSize,
                    label: 'LS',
                    value: _left,
                    onChanged: (v) {
                      setState(() => _left = v);
                      _send();
                    },
                  ),
                  const SizedBox(height: 6),
                  _miniHoldPill('L3', _buttons & 0x0040 != 0,
                      (d) => _setButton(0x0040, d)),
                ],
              ),
            ),

            // Inner Bottom-Left: D-Pad
            Positioned(
              left: pad.left + edgeH + stickSize + (isLandscape ? 18 : 8),
              bottom: pad.bottom + (isLandscape ? 16 : 16),
              child: _buildDpad(dpadBtn),
            ),

            // Bottom-Right: ABXY Diamond (Xbox color accents)
            Positioned(
              right: pad.right + edgeH,
              bottom: pad.bottom + (isLandscape ? 46 : 126),
              child: _buildAbxy(faceBtn),
            ),

            // Inner Bottom-Right: Right Analog Stick (RS) + R3
            Positioned(
              right: pad.right +
                  edgeH +
                  faceBtn * 2.6 +
                  (isLandscape ? 16 : 6),
              bottom: pad.bottom + (isLandscape ? 14 : 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _MultiTouchStick(
                    size: stickSize - 8,
                    label: 'RS',
                    value: _right,
                    onChanged: (v) {
                      setState(() => _right = v);
                      _send();
                    },
                  ),
                  const SizedBox(height: 6),
                  _miniHoldPill('R3', _buttons & 0x0080 != 0,
                      (d) => _setButton(0x0080, d)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDpad(double s) {
    return SizedBox(
      width: s * 3,
      height: s * 3,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Positioned(
            top: 0,
            child: _dpadCell('▲', s, 0x0001),
          ),
          Positioned(
            bottom: 0,
            child: _dpadCell('▼', s, 0x0002),
          ),
          Positioned(
            left: 0,
            child: _dpadCell('◀', s, 0x0004),
          ),
          Positioned(
            right: 0,
            child: _dpadCell('▶', s, 0x0008),
          ),
        ],
      ),
    );
  }

  Widget _dpadCell(String label, double s, int mask) {
    final pressed = _buttons & mask != 0;
    return _HoldZone(
      onChange: (d) => _setButton(mask, d),
      child: Container(
        width: s,
        height: s,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: pressed ? const Color(0xCC2F80ED) : const Color(0x88141922),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: pressed ? const Color(0xFF7CB4FF) : const Color(0x44FFFFFF),
            width: 1,
          ),
        ),
        child: Text(
          label,
          style: const TextStyle(color: Colors.white, fontSize: 13),
        ),
      ),
    );
  }

  Widget _buildAbxy(double s) {
    final box = s * 2.55;
    return SizedBox(
      width: box,
      height: box,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Positioned(
            top: 0,
            child: _faceCircle('Y', s, 0x8000, const Color(0xFFF59E0B)),
          ),
          Positioned(
            left: 0,
            child: _faceCircle('X', s, 0x4000, const Color(0xFF3B82F6)),
          ),
          Positioned(
            right: 0,
            child: _faceCircle('B', s, 0x2000, const Color(0xFFEF4444)),
          ),
          Positioned(
            bottom: 0,
            child: _faceCircle('A', s, 0x1000, const Color(0xFF22C55E)),
          ),
        ],
      ),
    );
  }

  Widget _faceCircle(String label, double s, int mask, Color accent) {
    final pressed = _buttons & mask != 0;
    return _HoldZone(
      onChange: (d) => _setButton(mask, d),
      child: Container(
        width: s,
        height: s,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: pressed ? accent.withOpacity(0.85) : const Color(0x88141922),
          border: Border.all(
            color: pressed ? Colors.white : accent.withOpacity(0.8),
            width: 1.6,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: pressed ? Colors.white : accent,
            fontSize: 15,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }

  Widget _shoulderBtn(
    String label,
    bool pressed,
    ValueChanged<bool> onChange, {
    required double width,
    required double height,
  }) {
    return _HoldZone(
      onChange: onChange,
      child: Container(
        width: width,
        height: height,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: pressed ? const Color(0xCC2F80ED) : const Color(0x88141922),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: pressed ? const Color(0xFF7CB4FF) : const Color(0x55FFFFFF),
            width: 1.1,
          ),
        ),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 12,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }

  Widget _miniHoldPill(
    String label,
    bool pressed,
    ValueChanged<bool> onChange,
  ) {
    return _HoldZone(
      onChange: onChange,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: pressed ? const Color(0xCC2F80ED) : const Color(0x77141922),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: pressed ? const Color(0xFF7CB4FF) : const Color(0x44FFFFFF),
            width: 0.9,
          ),
        ),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Widget _miniActionIcon(
    IconData icon,
    String tooltip,
    VoidCallback onTap, {
    Color color = Colors.white,
  }) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: 26,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: const Color(0x28FFFFFF),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, size: 15, color: color),
        ),
      ),
    );
  }
}

class _HoldZone extends StatelessWidget {
  const _HoldZone({required this.onChange, required this.child});

  final ValueChanged<bool> onChange;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) => onChange(true),
      onPointerUp: (_) => onChange(false),
      onPointerCancel: (_) => onChange(false),
      child: child,
    );
  }
}

class _MultiTouchStick extends StatefulWidget {
  const _MultiTouchStick({
    required this.size,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final double size;
  final String label;
  final Offset value;
  final ValueChanged<Offset> onChanged;

  @override
  State<_MultiTouchStick> createState() => _MultiTouchStickState();
}

class _MultiTouchStickState extends State<_MultiTouchStick> {
  int? _pointerId;

  void _update(Offset localPos) {
    final radius = widget.size / 2;
    final maxTravel = radius * 0.65;
    final delta = (localPos - Offset(radius, radius)) / maxTravel;
    final clamped = delta.distance > 1 ? delta / delta.distance : delta;
    widget.onChanged(clamped);
  }

  @override
  Widget build(BuildContext context) {
    final knobSize = widget.size * 0.42;
    final travel = widget.size * 0.28;
    final active = _pointerId != null;

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        if (_pointerId == null) {
          _pointerId = e.pointer;
          _update(e.localPosition);
        }
      },
      onPointerMove: (e) {
        if (_pointerId == e.pointer) {
          _update(e.localPosition);
        }
      },
      onPointerUp: (e) {
        if (_pointerId == e.pointer) {
          _pointerId = null;
          widget.onChanged(Offset.zero);
        }
      },
      onPointerCancel: (e) {
        if (_pointerId == e.pointer) {
          _pointerId = null;
          widget.onChanged(Offset.zero);
        }
      },
      child: SizedBox.square(
        dimension: widget.size,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: const Color(0x66141922),
            border: Border.all(
              color: active ? const Color(0xFF60A5FA) : const Color(0x55FFFFFF),
              width: 1.4,
            ),
          ),
          child: Center(
            child: Transform.translate(
              offset: widget.value * travel,
              child: Container(
                width: knobSize,
                height: knobSize,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: active
                      ? const Color(0xDD2F80ED)
                      : const Color(0xAA2A3442),
                  border: Border.all(
                    color: Colors.white70,
                    width: 1.2,
                  ),
                ),
                child: Text(
                  widget.label,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
