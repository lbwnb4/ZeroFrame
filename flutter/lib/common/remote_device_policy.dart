import 'dart:math';

enum RemoteDeviceKind {
  mobile,
  desktop,
  unknown,
}

RemoteDeviceKind classifyRemoteDevice(String platform) {
  switch (platform.trim().toLowerCase()) {
    case 'android':
    case 'ios':
      return RemoteDeviceKind.mobile;
    case 'windows':
    case 'mac os':
    case 'macos':
    case 'linux':
      return RemoteDeviceKind.desktop;
    default:
      return RemoteDeviceKind.unknown;
  }
}

String remoteDeviceKindLabel(RemoteDeviceKind kind) => switch (kind) {
      RemoteDeviceKind.mobile => '手机',
      RemoteDeviceKind.desktop => '电脑',
      RemoteDeviceKind.unknown => '设备',
    };

bool shouldAutoLandscape({
  required bool controllerIsMobile,
  required String controlledPlatform,
}) =>
    controllerIsMobile &&
    classifyRemoteDevice(controlledPlatform) == RemoteDeviceKind.desktop;

bool isSameAccount(String localAccount, String remoteAccount) {
  final a = localAccount.trim().toLowerCase();
  final b = remoteAccount.trim().toLowerCase();
  return a.isNotEmpty && a == b;
}

enum ExpiryPreset {
  min10('10 分钟', 10 * 60),
  min30('30 分钟', 30 * 60),
  hour1('1 小时', 60 * 60),
  hour24('24 小时', 24 * 60 * 60),
  day7('7 天', 7 * 24 * 60 * 60),
  never('永不过期', 0);

  const ExpiryPreset(this.label, this.durationSeconds);
  final String label;
  final int durationSeconds;
}

int computeExpiryTimestamp(ExpiryPreset preset, {int? nowSeconds}) {
  if (preset.durationSeconds <= 0) return 0;
  final now = nowSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return now + preset.durationSeconds;
}

bool isCredentialExpired(String expiresRaw, {int? nowSeconds}) {
  final ts = int.tryParse(expiresRaw.trim());
  if (ts == null || ts <= 0) return false;
  final now = nowSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return now > ts;
}

String formatExpiryStatus(String expiresRaw, {int? nowSeconds}) {
  final ts = int.tryParse(expiresRaw.trim());
  if (ts == null || ts <= 0) return '永不过期';
  final now = nowSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final remain = ts - now;
  if (remain <= 0) return '已过期';
  if (remain < 60) return '剩余不足 1 分钟';
  if (remain < 3600) return '剩余 ${(remain / 60).ceil()} 分钟';
  if (remain < 86400) return '剩余 ${(remain / 3600).ceil()} 小时';
  return '剩余 ${(remain / 86400).ceil()} 天';
}

bool isValidDeviceId(String id) =>
    id.length == 8 && RegExp(r'^[0-9]{8}$').hasMatch(id);

({int width, int height})? pickBestResolutionForAspectRatio({
  required double targetWidth,
  required double targetHeight,
  required List<({int width, int height})> candidates,
}) {
  if (targetWidth <= 0 || targetHeight <= 0 || candidates.isEmpty) {
    return null;
  }
  final targetRatio = targetWidth / targetHeight;
  final targetPixels = targetWidth * targetHeight;

  ({int width, int height})? best;
  double bestRatioDiff = double.infinity;
  double bestPixelDiff = double.infinity;

  for (final item in candidates) {
    if (item.width <= 0 || item.height <= 0) continue;
    final ratio = item.width / item.height;
    final ratioDiff = (ratio - targetRatio).abs();
    final pixelDiff = ((item.width * item.height) - targetPixels).abs();

    final isMuchCloserRatio = ratioDiff + 0.02 < bestRatioDiff;
    final isSimilarRatioCloserSize =
        (ratioDiff - bestRatioDiff).abs() <= 0.02 && pixelDiff < bestPixelDiff;

    if (best == null || isMuchCloserRatio || isSimilarRatioCloserSize) {
      best = item;
      bestRatioDiff = ratioDiff;
      bestPixelDiff = pixelDiff;
    }
  }
  return best;
}

({double left, double top, double width, double height})?
    computeControlledWindowFrame({
  required double controlledWidth,
  required double controlledHeight,
  required double screenLeft,
  required double screenTop,
  required double screenWidth,
  required double screenHeight,
  double chromeHeight = 32.0,
  double maxScreenFill = 0.92,
}) {
  if (controlledWidth <= 0 ||
      controlledHeight <= 0 ||
      screenWidth <= 0 ||
      screenHeight <= 0) {
    return null;
  }
  final maxContentW = screenWidth * maxScreenFill;
  final maxContentH =
      (screenHeight * maxScreenFill - chromeHeight).clamp(160.0, screenHeight);
  final scaleW = maxContentW / controlledWidth;
  final scaleH = maxContentH / controlledHeight;
  final scale = min(1.0, min(scaleW, scaleH));
  final targetW = (controlledWidth * scale).roundToDouble();
  final targetH = (controlledHeight * scale + chromeHeight).roundToDouble();
  final left = screenLeft + ((screenWidth - targetW) / 2).roundToDouble();
  final top = screenTop + ((screenHeight - targetH) / 2).roundToDouble();
  return (left: left, top: top, width: targetW, height: targetH);
}
