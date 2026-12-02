// This floating mouse widget simulates a physical mouse when connecting from mobile to desktop in touch mode.

import 'dart:async';
import 'dart:math';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/utils/image.dart';
import 'package:provider/provider.dart';

const Color _kBodyColor = Color(0xC81E2521);
const Color _kBodyBorderColor = Color(0x52FFFFFF);
const Color _kHighlightColor = Color(0xB8FFFFFF);
const Color _kTapDownColor = Color(0xD93B82F6);
const Color _kWheelActiveColor = Color(0xD922C55E);
const double _baseMouseWidth = 64.0;
const double _baseMouseHeight = 86.0;
const double _mouseBodyWidth = 54.0;
const double _mouseBodyHeight = 70.0;
const double _kShowPressedScale = 1.06;
const double kScaleMax = 1.8;
const double kScaleMin = 0.8;

double? _tryParseCoordinateFromEvt(Map<String, dynamic>? evt, String key) {
  if (evt == null) return null;
  final coord = evt[key];
  if (coord == null) return null;
  return double.tryParse(coord);
}

class FloatingMouse extends StatefulWidget {
  final FFI ffi;
  const FloatingMouse({
    super.key,
    required this.ffi,
  });

  @override
  State<FloatingMouse> createState() => _FloatingMouseState();
}

class _CanvasScrollState {
  static const double speedPressed = 3.0;
  final InputModel inputModel;
  final CanvasModel canvasModel;
  final int _intervalMillis = 30;
  Timer? _timer;
  double _dx = 0;
  double _dy = 0;
  double _speed = 1.0;
  Rect _displayRect = Rect.zero;
  Offset _mouseGlobalPosition = Offset.zero;

  _CanvasScrollState({required this.inputModel, required this.canvasModel});

  double get step => 5.0 * canvasModel.scale;

  set scrollX(double speed) {
    _dx = step;
    setSpeed(speed);
  }

  set scrollY(double speed) {
    _dy = step;
    setSpeed(speed);
  }

  void tryCancel() {
    _dx = 0;
    _dy = 0;
    if (_timer == null) return;
    _timer?.cancel();
    _timer = null;
  }

  void setPressedSpeed() {
    setSpeed(_speed > 0
        ? _CanvasScrollState.speedPressed
        : -_CanvasScrollState.speedPressed);
  }

  void setReleasedSpeed() {
    setSpeed(_speed > 0 ? 1.0 : -1.0);
  }

  void setSpeed(double newSpeed) {
    _speed = newSpeed;
    if (_speed > 0) {
      _speed = _speed.clamp(0.1, 10.0);
    } else {
      _speed = _speed.clamp(-10.0, -0.1);
    }
    if (_dx != 0) {
      _dx = step * _speed;
    } else if (_dy != 0) {
      _dy = step * _speed;
    }
  }

  void tryStart(Rect displayRect, Offset mouseGlobalPosition) {
    _displayRect = displayRect;
    _mouseGlobalPosition = mouseGlobalPosition;
    if (_timer != null) return;
    _timer = Timer.periodic(Duration(milliseconds: _intervalMillis), (timer) {
      if (_dx == 0 && _dy == 0) {
        tryCancel();
      } else {
        if (_dx != 0) {
          canvasModel.panX(_dx);
        }
        if (_dy != 0) {
          canvasModel.panY(_dy);
        }
        final evt = inputModel.processEventToPeer(
            InputModel.getMouseEventMove(), _mouseGlobalPosition,
            moveCanvas: false);
        if (shouldCancelScrollTimer(evt)) {
          tryCancel();
        }
      }
    });
  }

  bool shouldCancelScrollTimer(Map<String, dynamic>? evt) {
    if (evt == null) {
      return true;
    }
    double s = canvasModel.scale;
    assert(s > 0, 'canvasModel.scale should always be positive');
    if (s <= 0) {
      return true;
    }
    if (_dx != 0) {
      final x = _tryParseCoordinateFromEvt(evt, 'x');
      if (x == null) {
        return true;
      } else {
        if (_dx < 0) {
          if (isDoubleEqual(_displayRect.right - 1, x)) {
            return true;
          } else {
            final dxDisplay = _dx / s;
            if ((x - dxDisplay) > (_displayRect.right - 1)) {
              canvasModel.panX((x - _displayRect.right + 1) * s);
              return true;
            }
          }
        } else {
          if (isDoubleEqual(x, _displayRect.left)) {
            return true;
          } else {
            final dxDisplay = _dx / s;
            if ((x - dxDisplay) < _displayRect.left) {
              canvasModel.panX((x - _displayRect.left) * s);
              return true;
            }
          }
        }
      }
    }
    if (_dy != 0) {
      final y = _tryParseCoordinateFromEvt(evt, 'y');
      if (y == null) {
        return true;
      } else {
        if (_dy < 0) {
          if (isDoubleEqual(_displayRect.bottom - 1, y)) {
            return true;
          } else {
            final dyDisplay = _dy / s;
            if ((y - dyDisplay) > (_displayRect.bottom - 1)) {
              canvasModel.panY((y - _displayRect.bottom + 1) * s);
              return true;
            }
          }
        } else {
          if (isDoubleEqual(y, _displayRect.top)) {
            return true;
          } else {
            final dyDisplay = _dy / s;
            if ((y - dyDisplay) < _displayRect.top) {
              canvasModel.panY((y - _displayRect.top) * s);
              return true;
            }
          }
        }
      }
    }
    return false;
  }
}

class _FloatingMouseState extends State<FloatingMouse> {
  final _pressOrigins = <int, Offset>{};
  final GlobalKey _mouseWidgetKey = GlobalKey();
  final GlobalKey _cursorPaintKey = GlobalKey();

  Offset _position = Offset.zero;
  bool _isInitialized = false;
  double _baseMouseScale = 1.0;
  double _mouseScale = 1.0;
  bool _isExpanded = true;
  late final _CanvasScrollState _canvasScrollState;
  Orientation? _previousOrientation;
  Timer? _collapseTimer;
  late final VirtualMouseMode _virtualMouseMode;
  DateTime _lastLocalMoveAt = DateTime.fromMillisecondsSinceEpoch(0);
  double _lastSyncedRemoteX = double.nan;
  double _lastSyncedRemoteY = double.nan;

  void _resetCollapseTimer() {
    _collapseTimer?.cancel();
    if (_isExpanded) {
      _collapseTimer = Timer(const Duration(seconds: 7), () {
        if (mounted && _isExpanded) {
          final minMouseScale = (_baseMouseScale * 0.42);
          setState(() {
            _mouseScale = minMouseScale;
            _isExpanded = false;
            _position = _clampPosition(_position + _expandOffset, minMouseScale);
          });
        }
      });
    }
  }

  double get mouseWidth => _baseMouseWidth * _mouseScale;
  double get mouseHeight => _baseMouseHeight * _mouseScale;

  InputModel get _inputModel => widget.ffi.inputModel;
  CursorModel get _cursorModel => widget.ffi.cursorModel;
  CanvasModel get _canvasModel => widget.ffi.canvasModel;

  Offset get _expandOffset =>
      Offset(42 * _baseMouseScale, 8 * _baseMouseScale);

  Offset _clampPosition(Offset candidate, double scale) {
    final size = _canvasModel.size.width > 0 && _canvasModel.size.height > 0
        ? _canvasModel.size
        : MediaQuery.of(context).size;
    final maxX = max(0.0, size.width - _baseMouseWidth * scale);
    final maxY = max(0.0, size.height - _baseMouseHeight * scale);
    return Offset(
      candidate.dx.clamp(0.0, maxX),
      candidate.dy.clamp(0.0, maxY),
    );
  }

  @override
  void initState() {
    super.initState();
    _virtualMouseMode = widget.ffi.ffiModel.virtualMouseMode;
    _virtualMouseMode.addListener(_onVirtualMouseModeChanged);
    _cursorModel.addListener(_onRemoteCursorChanged);
    _canvasScrollState =
        _CanvasScrollState(inputModel: _inputModel, canvasModel: _canvasModel);
    _cursorModel.blockEvents = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _resetPosition();
        _resetCollapseTimer();
      }
    });
  }

  void _onRemoteCursorChanged() {
    if (!mounted || !_isInitialized || !_virtualMouseMode.showVirtualMouse) {
      return;
    }
    if (_cursorModel.gotMouseControl) {
      return;
    }
    if (DateTime.now().difference(_lastLocalMoveAt).inMilliseconds < 150) {
      return;
    }
    final rx = _cursorModel.x;
    final ry = _cursorModel.y;
    if (!rx.isFinite || !ry.isFinite || rx < -5000 || ry < -5000) {
      return;
    }
    if (isDoubleEqual(rx, _lastSyncedRemoteX) &&
        isDoubleEqual(ry, _lastSyncedRemoteY)) {
      return;
    }
    _lastSyncedRemoteX = rx;
    _lastSyncedRemoteY = ry;
    final targetX = rx * _canvasModel.scaleX + _canvasModel.x;
    final targetY =
        ry * _canvasModel.scaleY + _canvasModel.y + _canvasModel.getAdjustY();
    final next = _clampPosition(Offset(targetX, targetY), _mouseScale);
    if (!isDoubleEqual(next.dx, _position.dx) ||
        !isDoubleEqual(next.dy, _position.dy)) {
      setState(() {
        _position = next;
      });
    }
  }

  void _onVirtualMouseModeChanged() {
    if (mounted) {
      setState(() {
        if (_virtualMouseMode.showVirtualMouse) {
          _isExpanded = true;
          _resetCollapseTimer();
        }
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final currentOrientation = MediaQuery.of(context).orientation;
    if (_previousOrientation != null &&
        _previousOrientation != currentOrientation) {
      _resetPosition();
    }
    _previousOrientation = currentOrientation;
  }

  void _resetPosition() {
    setState(() {
      final size = MediaQuery.of(context).size;
      _position = Offset(
        (size.width - _baseMouseWidth * _mouseScale) / 2,
        (size.height - _baseMouseHeight * _mouseScale) / 2,
      );
      _isInitialized = true;
    });
  }

  @override
  void dispose() {
    _virtualMouseMode.removeListener(_onVirtualMouseModeChanged);
    _cursorModel.removeListener(_onRemoteCursorChanged);
    _canvasScrollState.tryCancel();
    _cursorModel.blockEvents = false;
    _collapseTimer?.cancel();
    super.dispose();
  }

  Offset _getMouseGlobalPosition() {
    // FloatingMouse lives inside the same canvas Stack as ImageView, so _position
    // is already in canvas-local coordinates (both in SafeArea adaptive mode and
    // edge-to-edge stretch mode) without any 1-frame pre-layout lag.
    return Offset(
      _position.dx,
      _position.dy - _canvasModel.getAdjustY(),
    );
  }

  static Offset? _getPositionFromMouseRetEvt(Map<String, dynamic>? evt) {
    final x = _tryParseCoordinateFromEvt(evt, 'x');
    final y = _tryParseCoordinateFromEvt(evt, 'y');
    if (x == null || y == null) {
      return null;
    }
    return Offset(x, y);
  }

  bool _isValueNearEdge(double edge, double value) {
    return (value - edge).abs() < 2.01;
  }

  bool _isValueAtEdge(double edge, double value) {
    return (value - edge).abs() < 0.01;
  }

  bool _isValueAtOrOutsideEdge(double edge, double? value) {
    return value == null || isDoubleEqual(value, edge);
  }

  bool _shouldAutoScrollIfCursorNearRemoteEdge(double remoteEdge,
      double remoteValue, double localEdge, double localValue) {
    if ((remoteEdge - remoteValue).abs() < 100.0) {
      if (!_isValueAtEdge(localEdge, localValue)) {
        return false;
      }
    }
    return true;
  }

  void _onMoveUpdateDelta(Offset delta) {
    _lastLocalMoveAt = DateTime.now();
    _cursorModel.takeMouseControl();
    _resetCollapseTimer();
    final size = _canvasModel.size.width > 0 && _canvasModel.size.height > 0
        ? _canvasModel.size
        : MediaQuery.of(context).size;
    Offset newPosition = _position + delta;
    double minX = 0;
    double minY = 0;
    double maxX = max(0.0, size.width - mouseWidth);
    double maxY = max(0.0, size.height - mouseHeight);
    newPosition = Offset(
      newPosition.dx.clamp(minX, maxX),
      newPosition.dy.clamp(minY, maxY),
    );
    setState(() {
      final isPositionChanged = !(isDoubleEqual(newPosition.dx, _position.dx) &&
          isDoubleEqual(newPosition.dy, _position.dy));
      _position = newPosition;
      if (!_isExpanded) {
        return;
      }

      Offset? mouseGlobalPosition;
      Offset? positionInRemoteDisplay;
      if (isPositionChanged) {
        mouseGlobalPosition = _getMouseGlobalPosition();
        final evt = _inputModel.handleMouse(
            InputModel.getMouseEventMove(), mouseGlobalPosition,
            moveCanvas: false);
        positionInRemoteDisplay = _getPositionFromMouseRetEvt(evt);
      }

      final displayRect = widget.ffi.ffiModel.displaysRect();
      if (displayRect == null) {
        _canvasScrollState.tryCancel();
        return;
      }

      mouseGlobalPosition ??= _getMouseGlobalPosition();
      if (positionInRemoteDisplay == null) {
        final evt = _inputModel.processEventToPeer(
            InputModel.getMouseEventMove(), mouseGlobalPosition,
            moveCanvas: false);
        positionInRemoteDisplay = _getPositionFromMouseRetEvt(evt);
      }

      if (_isValueNearEdge(minX, _position.dx)) {
        bool shouldStartScroll = true;
        if (_isValueAtOrOutsideEdge(
            displayRect.left, positionInRemoteDisplay?.dx)) {
          shouldStartScroll = false;
        }
        if (positionInRemoteDisplay != null) {
          if (!_shouldAutoScrollIfCursorNearRemoteEdge(displayRect.left,
              positionInRemoteDisplay.dx, minX, _position.dx)) {
            shouldStartScroll = false;
          }
        }
        if (!shouldStartScroll) {
          _canvasScrollState.tryCancel();
          return;
        }
        _canvasScrollState.scrollX = 1.0 * _CanvasScrollState.speedPressed;
      } else if (_isValueNearEdge(minY, _position.dy)) {
        bool shouldStartScroll = true;
        if (_isValueAtOrOutsideEdge(
            displayRect.top, positionInRemoteDisplay?.dy)) {
          shouldStartScroll = false;
        }
        if (positionInRemoteDisplay != null) {
          if (!_shouldAutoScrollIfCursorNearRemoteEdge(displayRect.top,
              positionInRemoteDisplay.dy, minY, _position.dy)) {
            shouldStartScroll = false;
          }
        }
        if (!shouldStartScroll) {
          _canvasScrollState.tryCancel();
          return;
        }
        _canvasScrollState.scrollY = 1.0 * _CanvasScrollState.speedPressed;
      } else if (_isValueNearEdge(maxX, _position.dx)) {
        bool shouldStartScroll = true;
        if (_isValueAtOrOutsideEdge(
            displayRect.right - 1, positionInRemoteDisplay?.dx)) {
          shouldStartScroll = false;
        }
        if (positionInRemoteDisplay != null) {
          if (!_shouldAutoScrollIfCursorNearRemoteEdge(displayRect.right - 1,
              positionInRemoteDisplay.dx, maxX, _position.dx)) {
            shouldStartScroll = false;
          }
        }
        if (!shouldStartScroll) {
          _canvasScrollState.tryCancel();
          return;
        }
        _canvasScrollState.scrollX = -1.0 * _CanvasScrollState.speedPressed;
      } else if (_isValueNearEdge(maxY, _position.dy)) {
        bool shouldStartScroll = true;
        if (_isValueAtOrOutsideEdge(
            displayRect.bottom - 1, positionInRemoteDisplay?.dy)) {
          shouldStartScroll = false;
        }
        if (positionInRemoteDisplay != null) {
          if (!_shouldAutoScrollIfCursorNearRemoteEdge(displayRect.bottom - 1,
              positionInRemoteDisplay.dy, maxY, _position.dy)) {
            shouldStartScroll = false;
          }
        }
        if (!shouldStartScroll) {
          _canvasScrollState.tryCancel();
          return;
        }
        _canvasScrollState.scrollY = -1.0 * _CanvasScrollState.speedPressed;
      } else {
        _canvasScrollState.tryCancel();
        return;
      }
      _canvasScrollState.tryStart(displayRect, mouseGlobalPosition);
    });
  }

  void _onDragHandleUpdate(DragUpdateDetails details) =>
      _onMoveUpdateDelta(details.delta);

  void _onBodyPointerMoveUpdate(PointerMoveEvent event) {
    final origin = _pressOrigins[event.pointer];
    if (origin != null) {
      if ((event.position - origin).distance < kTouchSlop) return;
      _pressOrigins.remove(event.pointer);
    }
    _onMoveUpdateDelta(event.delta);
  }

  @override
  Widget build(BuildContext context) {
    if (!_isInitialized) {
      return const Offstage();
    }
    final virtualMouseMode = _virtualMouseMode;
    if (!virtualMouseMode.showVirtualMouse) {
      return const Offstage();
    }
    _baseMouseScale = virtualMouseMode.virtualMouseScale;
    if (_isExpanded) {
      _mouseScale = _baseMouseScale;
    } else {
      _mouseScale = _baseMouseScale * 0.42;
    }
    return Stack(
      children: [
        Positioned(
          left: _position.dx,
          top: _position.dy,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) {
              _lastLocalMoveAt = DateTime.now();
              _cursorModel.takeMouseControl();
              if (event.kind == PointerDeviceKind.touch) {
                _pressOrigins[event.pointer] = event.position;
              }
            },
            onPointerUp: (event) => _pressOrigins.remove(event.pointer),
            onPointerCancel: (event) => _pressOrigins.remove(event.pointer),
            child: _buildMouseWithHide(),
          ),
        ),
      ],
    );
  }

  Widget _buildMouseWithHide() {
    final minMouseScale = _baseMouseScale * 0.42;
    if (!_isExpanded) {
      return SizedBox(
        width: mouseWidth,
        height: mouseHeight,
        child: GestureDetector(
          onPanUpdate: _onDragHandleUpdate,
          onTap: () {
            setState(() {
              _mouseScale = _baseMouseScale;
              _isExpanded = true;
              _position =
                  _clampPosition(_position - _expandOffset, _baseMouseScale);
            });
            _resetCollapseTimer();
          },
          child: MouseBody(
            mouseWidgetKey: _mouseWidgetKey,
            cursorModel: _cursorModel,
            inputModel: null,
            scale: _mouseScale,
            resetCollapseTimer: _resetCollapseTimer,
          ),
        ),
      );
    } else {
      return SizedBox(
        width: mouseWidth,
        height: mouseHeight,
        child: Column(
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CursorPaint(
                  key: _cursorPaintKey,
                  scale: (_mouseScale * 0.52).clamp(0.32, 0.78),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () {
                    _collapseTimer?.cancel();
                    setState(() {
                      _mouseScale = minMouseScale;
                      _isExpanded = false;
                      _position = _clampPosition(
                          _position + _expandOffset, minMouseScale);
                    });
                  },
                  child: SizedBox(
                    width: 14 * _mouseScale,
                    height: 14 * _mouseScale,
                    child: Center(
                      child: Container(
                        width: 12 * _mouseScale,
                        height: 12 * _mouseScale,
                        decoration: BoxDecoration(
                          color: _kBodyColor,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: _kBodyBorderColor,
                            width: 0.7,
                          ),
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.close,
                          color: Colors.white70,
                          size: 8.5 * _mouseScale,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            Padding(
              padding: EdgeInsets.only(left: 8 * _mouseScale),
              child: MouseBody(
                mouseWidgetKey: _mouseWidgetKey,
                cursorModel: _cursorModel,
                onPointerMoveUpdate: _onBodyPointerMoveUpdate,
                cancelCanvasScroll: _canvasScrollState.tryCancel,
                setCanvasScrollPressed: _canvasScrollState.setPressedSpeed,
                setCanvasScrollReleased: _canvasScrollState.setReleasedSpeed,
                inputModel: _inputModel,
                scale: _mouseScale,
                resetCollapseTimer: _resetCollapseTimer,
                getMousePosition: _getMouseGlobalPosition,
              ),
            ),
          ],
        ),
      );
    }
  }
}

enum _WheelZone { top, middle, bottom }

class MouseBody extends StatefulWidget {
  final GlobalKey mouseWidgetKey;
  final CursorModel cursorModel;
  final Function(PointerMoveEvent)? onPointerMoveUpdate;
  final Function()? cancelCanvasScroll;
  final Function()? setCanvasScrollPressed;
  final Function()? setCanvasScrollReleased;
  final InputModel? inputModel;
  final double scale;
  final Function()? resetCollapseTimer;
  final Offset Function()? getMousePosition;

  const MouseBody({
    super.key,
    required this.mouseWidgetKey,
    required this.cursorModel,
    required this.scale,
    this.inputModel,
    this.onPointerMoveUpdate,
    this.cancelCanvasScroll,
    this.setCanvasScrollPressed,
    this.setCanvasScrollReleased,
    this.resetCollapseTimer,
    this.getMousePosition,
  });

  @override
  State<MouseBody> createState() => _MouseBodyState();
}

class WidgetScale {
  final double scale;
  final double translateScale;

  const WidgetScale({required this.scale, required this.translateScale});

  static WidgetScale getScale(bool down, double s) {
    if (down) {
      return WidgetScale(
          scale: s * _kShowPressedScale,
          translateScale: s * (_kShowPressedScale - 1.0) * 0.5);
    } else {
      return WidgetScale(scale: s, translateScale: 0.0);
    }
  }
}

class _MouseBodyState extends State<MouseBody> {
  bool _leftDown = false;
  bool _rightDown = false;
  bool _dragDown = false;

  // Velocity-based vertical scroll wheel state
  static const double _kWheelDeadzonePx = 8.0;
  static const double _kWheelMaxDragPx = 135.0;
  static const int _kWheelFrameMs = 16;

  int? _wheelPointer;
  Offset? _wheelDownPos;
  _WheelZone _wheelDownZone = _WheelZone.middle;
  bool _wheelDragged = false;
  bool _wheelHoldFired = false;
  double _wheelDragOffsetY = 0.0;
  double _wheelTickBudget = 0.0;
  double _wheelVisualShift = 0.0;
  double _lastSpeedRatio = 0.0;
  int _wheelActiveDir = 0; // 1 = up, -1 = down, 0 = idle
  Timer? _wheelHoldDelayTimer;
  Timer? _wheelRepeatTimer;
  Timer? _wheelVelocityTimer;

  @override
  void dispose() {
    _cancelWheelTimers();
    if (_wheelPointer != null) {
      widget.cursorModel.blockEvents = false;
      _wheelPointer = null;
    }
    super.dispose();
  }

  void _cancelWheelTimers() {
    _wheelHoldDelayTimer?.cancel();
    _wheelHoldDelayTimer = null;
    _wheelRepeatTimer?.cancel();
    _wheelRepeatTimer = null;
    _wheelVelocityTimer?.cancel();
    _wheelVelocityTimer = null;
  }

  double _computeScrollTicksPerSec(double absOffsetY) {
    if (absOffsetY <= _kWheelDeadzonePx) return 0.0;
    final t = ((absOffsetY - _kWheelDeadzonePx) / _kWheelMaxDragPx)
        .clamp(0.0, 1.0);
    // Smooth power curve: ~2 ticks/s at small drag -> 60 ticks/s at max drag
    return 2.0 + 58.0 * pow(t, 1.85);
  }

  double get _wheelSpeedRatio {
    final absY = _wheelDragOffsetY.abs();
    if (!_wheelDragged || absY <= _kWheelDeadzonePx) return 0.0;
    return ((absY - _kWheelDeadzonePx) / _kWheelMaxDragPx).clamp(0.0, 1.0);
  }

  void _ensureVelocityTimerRunning(int pointer) {
    if (_wheelVelocityTimer != null) return;
    _wheelVelocityTimer =
        Timer.periodic(const Duration(milliseconds: _kWheelFrameMs), (_) {
      if (!mounted || _wheelPointer != pointer || !_wheelDragged) {
        _wheelVelocityTimer?.cancel();
        _wheelVelocityTimer = null;
        return;
      }
      final offsetY = _wheelDragOffsetY;
      final ticksPerSec = _computeScrollTicksPerSec(offsetY.abs());
      if (ticksPerSec <= 0.0) {
        _wheelTickBudget = 0.0;
        return;
      }
      final dir = offsetY < 0 ? 1 : -1;
      _wheelTickBudget += ticksPerSec * (_kWheelFrameMs / 1000.0);
      final emitCount = min(2, _wheelTickBudget.floor());
      if (emitCount > 0) {
        _wheelTickBudget = (_wheelTickBudget - emitCount).clamp(0.0, 2.0);
        widget.resetCollapseTimer?.call();
        for (int i = 0; i < emitCount; i++) {
          widget.inputModel?.scroll(dir);
        }
      }
    });
  }

  void _onWheelPointerDown(PointerDownEvent event, double trackHeight) {
    if (widget.inputModel == null || _wheelPointer != null) return;
    widget.cursorModel.takeMouseControl();
    widget.resetCollapseTimer?.call();
    final ratio = (event.localPosition.dy / trackHeight).clamp(0.0, 1.0);
    final zone = ratio < 0.30
        ? _WheelZone.top
        : (ratio > 0.70 ? _WheelZone.bottom : _WheelZone.middle);

    _cancelWheelTimers();
    _wheelPointer = event.pointer;
    _wheelDownPos = event.position;
    _wheelDownZone = zone;
    _wheelDragged = false;
    _wheelHoldFired = false;
    _wheelDragOffsetY = 0.0;
    _wheelTickBudget = 0.0;
    widget.cursorModel.blockEvents = true;

    setState(() {
      _wheelActiveDir =
          zone == _WheelZone.top ? 1 : (zone == _WheelZone.bottom ? -1 : 0);
      _wheelVisualShift = 0.0;
    });

    if (zone == _WheelZone.top || zone == _WheelZone.bottom) {
      final dir = zone == _WheelZone.top ? 1 : -1;
      _wheelHoldDelayTimer = Timer(const Duration(milliseconds: 220), () {
        if (!mounted || _wheelPointer != event.pointer || _wheelDragged) return;
        _wheelHoldFired = true;
        widget.resetCollapseTimer?.call();
        widget.inputModel?.scroll(dir);
        _wheelRepeatTimer =
            Timer.periodic(const Duration(milliseconds: 90), (_) {
          if (!mounted || _wheelPointer != event.pointer || _wheelDragged) {
            _wheelRepeatTimer?.cancel();
            _wheelRepeatTimer = null;
            return;
          }
          widget.resetCollapseTimer?.call();
          widget.inputModel?.scroll(dir);
        });
      });
    }
  }

  void _onWheelPointerMove(PointerMoveEvent event) {
    if (widget.inputModel == null || _wheelPointer != event.pointer) return;
    final downPos = _wheelDownPos;
    if (downPos == null) return;
    widget.resetCollapseTimer?.call();

    final offsetY = event.position.dy - downPos.dy;
    final absY = offsetY.abs();

    if (!_wheelDragged) {
      if (absY < _kWheelDeadzonePx) return;
      _wheelDragged = true;
      _wheelHoldDelayTimer?.cancel();
      _wheelHoldDelayTimer = null;
      _wheelRepeatTimer?.cancel();
      _wheelRepeatTimer = null;
      _wheelDragOffsetY = offsetY;
      final dir = offsetY < 0 ? 1 : -1;
      _wheelTickBudget = 0.0;
      widget.inputModel?.scroll(dir);
      _ensureVelocityTimerRunning(event.pointer);
      setState(() {
        _wheelActiveDir = dir;
        _wheelVisualShift = (offsetY / 28.0).clamp(-4.5, 4.5);
      });
      return;
    }

    final prevDir = _wheelActiveDir;
    final nextDir =
        absY <= _kWheelDeadzonePx ? 0 : (offsetY < 0 ? 1 : -1);
    _wheelDragOffsetY = offsetY;

    // Immediate notch when reversing direction across center
    if (nextDir != 0 && nextDir != prevDir) {
      _wheelTickBudget = 0.0;
      widget.inputModel?.scroll(nextDir);
    }

    final nextShift = absY <= _kWheelDeadzonePx
        ? 0.0
        : (offsetY / 32.0).clamp(-4.5, 4.5);
    final nextSpeedRatio = _wheelSpeedRatio;
    if (nextDir != prevDir ||
        (nextShift - _wheelVisualShift).abs() > 0.2 ||
        (nextSpeedRatio - _lastSpeedRatio).abs() > 0.05) {
      setState(() {
        _wheelActiveDir = nextDir;
        _wheelVisualShift = nextShift;
        _lastSpeedRatio = nextSpeedRatio;
      });
    }
  }

  void _onWheelPointerEnd(int pointer, {required bool cancelled}) {
    if (_wheelPointer != pointer) return;
    _cancelWheelTimers();
    widget.cursorModel.blockEvents = false;
    final dragged = _wheelDragged;
    final holdFired = _wheelHoldFired;
    final zone = _wheelDownZone;
    _wheelPointer = null;
    _wheelDownPos = null;
    _wheelDragged = false;
    _wheelHoldFired = false;
    _wheelDragOffsetY = 0.0;
    _wheelTickBudget = 0.0;

    if (!cancelled && !dragged && !holdFired && widget.inputModel != null) {
      widget.resetCollapseTimer?.call();
      if (zone == _WheelZone.top) {
        widget.inputModel?.scroll(1);
      } else if (zone == _WheelZone.bottom) {
        widget.inputModel?.scroll(-1);
      } else {
        widget.inputModel?.tapDown(MouseButtons.wheel);
        widget.inputModel?.tapUp(MouseButtons.wheel);
      }
    }

    if (mounted) {
      setState(() {
        _wheelActiveDir = 0;
        _wheelVisualShift = 0.0;
        _lastSpeedRatio = 0.0;
      });
    }
  }

  Widget _buildWheelTrack(double s) {
    final trackW = 18.0 * s;
    final trackH = 48.0 * s;
    final isActive = _wheelPointer != null;
    final isUp = isActive && _wheelActiveDir > 0;
    final isDown = isActive && _wheelActiveDir < 0;
    final isMidPress = isActive && _wheelActiveDir == 0;
    final speedRatio = _wheelSpeedRatio;
    final activeColor = isMidPress
        ? _kTapDownColor
        : (Color.lerp(_kWheelActiveColor, const Color(0xE6F59E0B), speedRatio) ??
            _kWheelActiveColor);

    final speedTier = !isActive || !_wheelDragged || _wheelActiveDir == 0
        ? 0
        : (speedRatio < 0.28 ? 1 : (speedRatio < 0.65 ? 2 : 3));
    final speedText = speedTier == 0
        ? ''
        : (_wheelActiveDir > 0 ? '▲' : '▼') * speedTier;

    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.center,
      children: [
        Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) => _onWheelPointerDown(e, trackH),
          onPointerMove: _onWheelPointerMove,
          onPointerUp: (e) => _onWheelPointerEnd(e.pointer, cancelled: false),
          onPointerCancel: (e) =>
              _onWheelPointerEnd(e.pointer, cancelled: true),
          child: Container(
            width: trackW,
            height: trackH,
            decoration: BoxDecoration(
              color: isActive ? activeColor : const Color(0xE02A332E),
              borderRadius: BorderRadius.circular(9 * s),
              border: Border.all(
                color: isActive
                    ? Colors.white.withOpacity(0.85)
                    : _kBodyBorderColor,
                width: 0.9,
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 1.5 * s),
                  child: Icon(
                    Icons.keyboard_arrow_up_rounded,
                    size: 11 * s,
                    color: isUp ? Colors.white : _kHighlightColor,
                  ),
                ),
                Transform.translate(
                  offset: Offset(0, _wheelVisualShift * s),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _wheelGroove(7 * s, s, isActive),
                      SizedBox(height: 2.2 * s),
                      _wheelGroove(9 * s, s, isActive),
                      SizedBox(height: 2.2 * s),
                      _wheelGroove(7 * s, s, isActive),
                    ],
                  ),
                ),
                Padding(
                  padding: EdgeInsets.only(bottom: 1.5 * s),
                  child: Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 11 * s,
                    color: isDown ? Colors.white : _kHighlightColor,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (speedTier > 0)
          Positioned(
            top: _wheelActiveDir > 0 ? -18 * s : null,
            bottom: _wheelActiveDir < 0 ? -18 * s : null,
            child: IgnorePointer(
              child: Container(
                padding: EdgeInsets.symmetric(
                    horizontal: 5 * s, vertical: 1.5 * s),
                decoration: BoxDecoration(
                  color: const Color(0xE018201C),
                  borderRadius: BorderRadius.circular(8 * s),
                  border: Border.all(
                    color: activeColor.withOpacity(0.9),
                    width: 0.8,
                  ),
                ),
                child: Text(
                  speedText,
                  style: TextStyle(
                    fontSize: 8.5 * s,
                    height: 1.1,
                    fontWeight: FontWeight.w700,
                    color: activeColor,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _wheelGroove(double width, double s, bool active) {
    return Container(
      width: width,
      height: 1.6 * s,
      decoration: BoxDecoration(
        color: active ? Colors.white : _kHighlightColor,
        borderRadius: BorderRadius.circular(1),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.scale;
    final leftScale = WidgetScale.getScale(_leftDown, s);
    final rightScale = WidgetScale.getScale(_rightDown, s);
    final bodyW = _mouseBodyWidth * s;
    final bodyH = _mouseBodyHeight * s;
    final topH = 35.0 * s;
    final sideBtnBaseW = 18.0;

    return Row(
      children: [
        SizedBox(
          key: widget.mouseWidgetKey,
          width: bodyW,
          height: bodyH,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Column(
                children: [
                  SizedBox(
                    height: topH,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        // Left button
                        Transform.translate(
                          offset: Offset(
                              -sideBtnBaseW * leftScale.translateScale,
                              -18 * leftScale.translateScale),
                          child: SizedBox(
                            width: sideBtnBaseW * leftScale.scale,
                            child: Listener(
                              onPointerMove: widget.onPointerMoveUpdate,
                              onPointerDown: widget.inputModel != null
                                  ? (event) {
                                      widget.cursorModel.takeMouseControl();
                                      widget.resetCollapseTimer?.call();
                                      setState(() {
                                        _leftDown = true;
                                        widget.inputModel?.handleMouse(
                                            InputModel.getMouseEventMove(),
                                            widget.getMousePosition?.call() ??
                                                Offset.zero,
                                            moveCanvas: false);
                                        widget.inputModel
                                            ?.tapDown(MouseButtons.left);
                                      });
                                    }
                                  : null,
                              onPointerUp: widget.inputModel != null
                                  ? (event) => setState(() {
                                        _leftDown = false;
                                        widget.inputModel
                                            ?.tapUp(MouseButtons.left);
                                        widget.cancelCanvasScroll?.call();
                                      })
                                  : null,
                              onPointerCancel: widget.inputModel != null
                                  ? (event) => setState(() {
                                        _leftDown = false;
                                        widget.inputModel
                                            ?.tapUp(MouseButtons.left);
                                        widget.cancelCanvasScroll?.call();
                                      })
                                  : null,
                              child: Container(
                                decoration: BoxDecoration(
                                  color:
                                      _leftDown ? _kTapDownColor : _kBodyColor,
                                  border: Border.all(
                                    color: _kBodyBorderColor,
                                    width: 0.8,
                                  ),
                                  borderRadius: BorderRadius.only(
                                    topLeft: Radius.circular(18 * s),
                                    bottomLeft: Radius.circular(3 * s),
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  'L',
                                  style: TextStyle(
                                    fontSize: 9 * s,
                                    fontWeight: FontWeight.w700,
                                    color: _leftDown
                                        ? Colors.white
                                        : _kHighlightColor,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const Spacer(),
                        // Right button
                        Transform.translate(
                          offset: Offset(
                              sideBtnBaseW * rightScale.translateScale,
                              -18 * rightScale.translateScale),
                          child: SizedBox(
                            width: sideBtnBaseW * rightScale.scale,
                            child: Listener(
                              onPointerMove: widget.onPointerMoveUpdate,
                              onPointerDown: widget.inputModel != null
                                  ? (event) {
                                      widget.cursorModel.takeMouseControl();
                                      widget.resetCollapseTimer?.call();
                                      setState(() {
                                        _rightDown = true;
                                        widget.inputModel?.handleMouse(
                                            InputModel.getMouseEventMove(),
                                            widget.getMousePosition?.call() ??
                                                Offset.zero,
                                            moveCanvas: false);
                                        widget.inputModel
                                            ?.tapDown(MouseButtons.right);
                                      });
                                    }
                                  : null,
                              onPointerUp: widget.inputModel != null
                                  ? (event) => setState(() {
                                        _rightDown = false;
                                        widget.inputModel
                                            ?.tapUp(MouseButtons.right);
                                        widget.cancelCanvasScroll?.call();
                                      })
                                  : null,
                              onPointerCancel: widget.inputModel != null
                                  ? (event) => setState(() {
                                        _rightDown = false;
                                        widget.inputModel
                                            ?.tapUp(MouseButtons.right);
                                        widget.cancelCanvasScroll?.call();
                                      })
                                  : null,
                              child: Container(
                                decoration: BoxDecoration(
                                  color:
                                      _rightDown ? _kTapDownColor : _kBodyColor,
                                  border: Border.all(
                                    color: _kBodyBorderColor,
                                    width: 0.8,
                                  ),
                                  borderRadius: BorderRadius.only(
                                    topRight: Radius.circular(18 * s),
                                    bottomRight: Radius.circular(3 * s),
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  'R',
                                  style: TextStyle(
                                    fontSize: 9 * s,
                                    fontWeight: FontWeight.w700,
                                    color: _rightDown
                                        ? Colors.white
                                        : _kHighlightColor,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(height: 1.5 * s),
                  // Bottom palm / drag area
                  Expanded(
                    child: Listener(
                      onPointerMove: widget.onPointerMoveUpdate,
                      onPointerDown: widget.inputModel != null
                          ? (event) {
                              widget.cursorModel.takeMouseControl();
                              widget.resetCollapseTimer?.call();
                              setState(() {
                                _dragDown = true;
                              });
                              widget.setCanvasScrollPressed?.call();
                            }
                          : null,
                      onPointerUp: widget.inputModel != null
                          ? (event) {
                              setState(() {
                                _dragDown = false;
                              });
                              widget.setCanvasScrollReleased?.call();
                            }
                          : null,
                      onPointerCancel: widget.inputModel != null
                          ? (event) {
                              setState(() {
                                _dragDown = false;
                              });
                              widget.setCanvasScrollReleased?.call();
                            }
                          : null,
                      behavior: HitTestBehavior.opaque,
                      child: CustomPaint(
                        painter: DragAreaTopIndentPainter(
                          color: _dragDown ? _kTapDownColor : _kBodyColor,
                          borderColor: _kBodyBorderColor,
                          scale: widget.scale,
                        ),
                        child: Container(
                          width: bodyW,
                          alignment: Alignment.center,
                          padding: EdgeInsets.only(top: 5 * s),
                          child: Transform.rotate(
                            angle: pi / 2,
                            child: Icon(
                              Icons.drag_indicator,
                              color: _kHighlightColor,
                              size: 13 * s,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              // Center vertical scroll wheel track (on top for full hit-testing)
              Positioned(
                left: (bodyW - 18.0 * s) / 2,
                top: -1.5 * s,
                child: _buildWheelTrack(s),
              ),
            ],
          ),
        ),
        const Spacer(),
      ],
    );
  }
}

class DragAreaTopIndentPainter extends CustomPainter {
  final double scale;
  final Color color;
  final Color borderColor;

  DragAreaTopIndentPainter({
    required this.color,
    required this.borderColor,
    required this.scale,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final fillPaint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final rect = Rect.fromLTWH(0, 0, size.width, size.height);
    final rrect = RRect.fromRectAndCorners(
      rect,
      topLeft: Radius.circular(3 * scale),
      topRight: Radius.circular(3 * scale),
      bottomLeft: Radius.circular(28 * scale),
      bottomRight: Radius.circular(28 * scale),
    );
    canvas.saveLayer(Offset.zero & size, Paint());
    canvas.drawRRect(rrect, fillPaint);
    final clearPaint = Paint()..blendMode = BlendMode.dstOut;
    canvas.drawArc(
      Rect.fromCenter(
        center: Offset(size.width / 2, 0),
        width: 21 * scale,
        height: 18 * scale,
      ),
      0,
      pi,
      false,
      clearPaint,
    );
    canvas.restore();

    final strokePaint = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;
    canvas.drawRRect(rrect, strokePaint);
  }

  @override
  bool shouldRepaint(covariant DragAreaTopIndentPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.borderColor != borderColor ||
        oldDelegate.scale != scale;
  }
}

class CursorPaint extends StatelessWidget {
  final double scale;
  CursorPaint({super.key, required this.scale});

  @override
  Widget build(BuildContext context) {
    final cursorModel = Provider.of<CursorModel>(context);
    double hotx = cursorModel.hotx;
    double hoty = cursorModel.hoty;
    var image = cursorModel.image;
    if (image == null) {
      if (preDefaultCursor.image != null) {
        image = preDefaultCursor.image;
        hotx = preDefaultCursor.image!.width / 2;
        hoty = preDefaultCursor.image!.height / 2;
      }
    }
    if (image == null) {
      return const Offstage();
    }
    assert(scale > 0, 'scale should always be positive');
    if (scale <= 0) {
      return const Offstage();
    }
    return CustomPaint(
      painter: ImagePainter(image: image, x: -hotx, y: -hoty, scale: scale),
    );
  }
}
