import 'package:flutter_hbb/common/remote_device_policy.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('classifies controller and controlled device platforms', () {
    expect(classifyRemoteDevice(kPeerPlatformAndroid), RemoteDeviceKind.mobile);
    expect(classifyRemoteDevice(kPeerPlatformIOS), RemoteDeviceKind.mobile);
    expect(
        classifyRemoteDevice(kPeerPlatformWindows), RemoteDeviceKind.desktop);
    expect(classifyRemoteDevice(kPeerPlatformMacOS), RemoteDeviceKind.desktop);
    expect(classifyRemoteDevice(kPeerPlatformLinux), RemoteDeviceKind.desktop);
    expect(classifyRemoteDevice(''), RemoteDeviceKind.unknown);

    expect(remoteDeviceKindLabel(RemoteDeviceKind.mobile), '手机');
    expect(remoteDeviceKindLabel(RemoteDeviceKind.desktop), '电脑');
  });

  test('auto-landscape triggers only when mobile controls a desktop', () {
    expect(
      shouldAutoLandscape(
        controllerIsMobile: true,
        controlledPlatform: kPeerPlatformWindows,
      ),
      isTrue,
    );
    expect(
      shouldAutoLandscape(
        controllerIsMobile: true,
        controlledPlatform: kPeerPlatformMacOS,
      ),
      isTrue,
    );
    expect(
      shouldAutoLandscape(
        controllerIsMobile: true,
        controlledPlatform: kPeerPlatformLinux,
      ),
      isTrue,
    );
    expect(
      shouldAutoLandscape(
        controllerIsMobile: true,
        controlledPlatform: kPeerPlatformAndroid,
      ),
      isFalse,
    );
    expect(
      shouldAutoLandscape(
        controllerIsMobile: false,
        controlledPlatform: kPeerPlatformWindows,
      ),
      isFalse,
    );
  });

  test('same-account matching is trimmed and case-insensitive', () {
    expect(isSameAccount(' Alice ', 'alice'), isTrue);
    expect(isSameAccount('alice', 'bob'), isFalse);
    expect(isSameAccount('', ''), isFalse);
  });

  test('credential expiry and invite code generation work as expected', () {
    expect(computeExpiryTimestamp(ExpiryPreset.never, nowSeconds: 1000), 0);
    expect(computeExpiryTimestamp(ExpiryPreset.min10, nowSeconds: 1000), 1600);
    expect(isCredentialExpired('0', nowSeconds: 5000), isFalse);
    expect(isCredentialExpired('2000', nowSeconds: 1000), isFalse);
    expect(isCredentialExpired('999', nowSeconds: 1000), isTrue);
    expect(formatExpiryStatus('0', nowSeconds: 1000), '永不过期');
    expect(formatExpiryStatus('999', nowSeconds: 1000), '已过期');
    expect(formatExpiryStatus('1600', nowSeconds: 1000), '剩余 10 分钟');

    expect(isValidDeviceId('01234567'), isTrue);
    for (final id in ['1234567', '123456789', '１２３４５６７８', '1234567a']) {
      expect(isValidDeviceId(id), isFalse);
    }
  });

  test('picks closest remote resolution matching controller aspect ratio', () {
    const candidates = [
      (width: 2560, height: 1440), // 16:9
      (width: 1920, height: 1080), // 16:9
      (width: 1920, height: 1200), // 16:10
      (width: 1600, height: 1200), // 4:3
    ];
    expect(
      pickBestResolutionForAspectRatio(
        targetWidth: 2560,
        targetHeight: 1600, // 16:10
        candidates: candidates,
      ),
      (width: 1920, height: 1200),
    );
    expect(
      pickBestResolutionForAspectRatio(
        targetWidth: 1920,
        targetHeight: 1080, // 16:9
        candidates: candidates,
      ),
      (width: 1920, height: 1080),
    );
  });

  test(
      'computes window frame preserving controlled resolution and aspect ratio',
      () {
    // 1920x1080 controlled screen on a 1920x1040 visible desktop: scales down proportionally.
    final scaled = computeControlledWindowFrame(
      controlledWidth: 1920,
      controlledHeight: 1080,
      screenLeft: 0,
      screenTop: 0,
      screenWidth: 1920,
      screenHeight: 1040,
      chromeHeight: 32,
    );
    expect(scaled, isNotNull);
    expect(scaled!.width <= 1920 * 0.92 + 1, isTrue);
    expect(scaled.height <= 1040 * 0.92 + 1, isTrue);
    final contentRatio = scaled.width / (scaled.height - 32);
    expect((contentRatio - (1920 / 1080)).abs() < 0.01, isTrue);

    // 1280x720 controlled screen on a 2560x1400 monitor: follows exact 1280x720.
    final exact = computeControlledWindowFrame(
      controlledWidth: 1280,
      controlledHeight: 720,
      screenLeft: 0,
      screenTop: 0,
      screenWidth: 2560,
      screenHeight: 1400,
      chromeHeight: 32,
    );
    expect(exact, isNotNull);
    expect(exact!.width, 1280);
    expect(exact.height, 752);
  });
}
