import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';

const int kExtraDisplayCustomFlag = 0x40000000;

/// Resolution + refresh rate specification for a Wireless Extended Secondary Display.
class WirelessDisplaySpec {
  final int width;
  final int height;
  final int hz;

  const WirelessDisplaySpec({
    required this.width,
    required this.height,
    this.hz = 120,
  });

  /// Compute an 8-pixel-aligned resolution preserving the local screen's exact aspect ratio.
  /// - Desktop: native physical pixels up to 3840x2160.
  /// - Tablet (shortest logical side >= 600dp): long edge capped at 2560.
  /// - Phone: long edge capped at 1920 so Windows UI stays readable while keeping 0 black bars.
  factory WirelessDisplaySpec.forLocalScreen({
    required double physicalWidth,
    required double physicalHeight,
    required double shortestLogicalSide,
    required bool isDesktopDevice,
    int targetHz = 120,
  }) {
    final safeW = physicalWidth.isFinite && physicalWidth > 0 ? physicalWidth : 1920.0;
    final safeH = physicalHeight.isFinite && physicalHeight > 0 ? physicalHeight : 1080.0;
    final maxLongEdge = isDesktopDevice
        ? 3840.0
        : (shortestLogicalSide >= 600.0 ? 2560.0 : 1920.0);
    final longEdge = math.max(safeW, safeH);
    final scale = longEdge > maxLongEdge ? (maxLongEdge / longEdge) : 1.0;

    int align8(double value, int minVal, int maxVal) {
      final rounded = ((value * scale) / 8.0).round() * 8;
      return rounded.clamp(minVal, maxVal);
    }

    final w = align8(safeW, 640, 3840);
    final h = align8(safeH, 480, 3840);
    return WirelessDisplaySpec(
      width: w,
      height: h,
      hz: targetHz.clamp(60, 240),
    );
  }

  /// Bit-packed `ToggleVirtualDisplay.display` payload matching Rust `decode_extra_display_request`.
  int encodeRequest() {
    final wUnits = (width ~/ 8).clamp(80, 511);
    final hUnits = (height ~/ 8).clamp(60, 511);
    final clampedHz = hz.clamp(60, 240);
    return kExtraDisplayCustomFlag |
        (wUnits << 21) |
        (hUnits << 12) |
        (clampedHz << 4);
  }

  String get label => '$width×$height · ${hz}Hz';
}

/// Find the primary display index (Windows always places primary at origin `(0, 0)`).
int primaryDisplayIndexOf(PeerInfo pi) {
  final originIdx = pi.displays.indexWhere((d) => d.x == 0 && d.y == 0);
  if (originIdx >= 0) return originIdx;
  if (pi.primaryDisplay >= 0 && pi.primaryDisplay < pi.displays.length) {
    return pi.primaryDisplay;
  }
  return 0;
}

/// Locate the newly added secondary display index after `ToggleVirtualDisplay(on: true)`.
int findNewSecondaryDisplayIndex({
  required List<Display> displays,
  required int primaryIdx,
  required int targetWidth,
  required int targetHeight,
}) {
  if (displays.isEmpty) return 0;
  for (var i = displays.length - 1; i >= 0; i--) {
    if (i == primaryIdx) continue;
    final d = displays[i];
    if (d.width == targetWidth && d.height == targetHeight) {
      return i;
    }
  }
  for (var i = displays.length - 1; i >= 0; i--) {
    if (i != primaryIdx) return i;
  }
  return primaryIdx;
}

class _ActiveWirelessState {
  final WirelessDisplaySpec spec;
  final bool enteredFullscreen;

  const _ActiveWirelessState({
    required this.spec,
    required this.enteredFullscreen,
  });
}

/// Manages one-click Wireless Extended Secondary Display sessions across Desktop and Mobile.
class WirelessDisplayController {
  WirelessDisplayController._();
  static final WirelessDisplayController instance =
      WirelessDisplayController._();

  final Map<String, _ActiveWirelessState> _activeByPeer = {};
  final Map<String, VoidCallback> _pendingCancels = {};

  bool isActive(String peerId, PeerInfo pi) {
    final active = _activeByPeer[peerId];
    if (active == null) return false;
    final vddCount = pi.isAmyuniIdd
        ? pi.amyuniVirtualDisplayCount
        : pi.RustDeskVirtualDisplays.length;
    if (vddCount <= 0 && pi.displays.length <= 1) {
      _activeByPeer.remove(peerId);
      return false;
    }
    return true;
  }

  String? activeLabel(String peerId) => _activeByPeer[peerId]?.spec.label;

  void clearState(String peerId) {
    _pendingCancels.remove(peerId)?.call();
    _activeByPeer.remove(peerId);
  }

  WirelessDisplaySpec detectLocalSpec(
    BuildContext context, {
    int targetHz = 120,
  }) {
    final view = View.of(context);
    final physical = view.physicalSize;
    final media = MediaQuery.of(context);
    return WirelessDisplaySpec.forLocalScreen(
      physicalWidth: physical.width,
      physicalHeight: physical.height,
      shortestLogicalSide: media.size.shortestSide,
      isDesktopDevice: isDesktop,
      targetHz: targetHz,
    );
  }

  Future<void> enter({
    required BuildContext context,
    required FFI ffi,
    required String peerId,
    int targetHz = 120,
  }) async {
    final spec = detectLocalSpec(context, targetHz: targetHz);
    final pi = ffi.ffiModel.pi;
    final prevCount = pi.displays.length;
    final sessionId = ffi.sessionId;

    _pendingCancels.remove(peerId)?.call();

    // Configure high refresh rate and adaptive full-bleed view before adding the secondary screen.
    bind.sessionSetCustomFps(sessionId: sessionId, fps: spec.hz);
    await bind.sessionSetViewStyle(
      sessionId: sessionId,
      value: kRemoteViewStyleAdaptive,
    );
    ffi.canvasModel.updateViewStyle();

    var enteredFs = false;
    if (isDesktop) {
      final alreadyFs = stateGlobal.fullscreen.value;
      if (!alreadyFs) {
        enteredFs = true;
      }
    }
    _activeByPeer[peerId] = _ActiveWirelessState(
      spec: spec,
      enteredFullscreen: enteredFs,
    );

    Timer? timeout;
    void Function()? listener;
    void cleanup() {
      timeout?.cancel();
      timeout = null;
      if (listener != null) {
        ffi.ffiModel.removeListener(listener!);
        listener = null;
      }
      _pendingCancels.remove(peerId);
    }

    listener = () {
      final curPi = ffi.ffiModel.pi;
      if (curPi.displays.length > prevCount) {
        final primaryIdx = primaryDisplayIndexOf(curPi);
        final newIdx = findNewSecondaryDisplayIndex(
          displays: curPi.displays,
          primaryIdx: primaryIdx,
          targetWidth: spec.width,
          targetHeight: spec.height,
        );
        cleanup();
        openMonitorInTheSameTab(newIdx, ffi, curPi);
        if (isDesktop && enteredFs) {
          stateGlobal.setFullscreen(true);
        } else if (!isDesktop) {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        }
        showToast('已进入无线副屏（${spec.label}），主机鼠标可直接滑入');
      }
    };

    _pendingCancels[peerId] = cleanup;
    ffi.ffiModel.addListener(listener!);
    timeout = Timer(const Duration(seconds: 9), () {
      cleanup();
    });

    bind.sessionToggleVirtualDisplay(
      sessionId: sessionId,
      index: spec.encodeRequest(),
      on: true,
    );
    showToast('正在创建 ${spec.label} 无线扩展副屏...');
  }

  Future<void> exit({
    required FFI ffi,
    required String peerId,
  }) async {
    _pendingCancels.remove(peerId)?.call();
    final state = _activeByPeer.remove(peerId);
    final curPi = ffi.ffiModel.pi;
    final primaryIdx = primaryDisplayIndexOf(curPi);
    if (curPi.currentDisplay != primaryIdx) {
      openMonitorInTheSameTab(primaryIdx, ffi, curPi);
    }
    bind.sessionToggleVirtualDisplay(
      sessionId: ffi.sessionId,
      index: 0,
      on: false,
    );
    if (isDesktop && (state?.enteredFullscreen ?? false)) {
      await stateGlobal.setFullscreen(false);
    }
    showToast('已退出无线副屏，虚拟显示器已回收');
  }
}
