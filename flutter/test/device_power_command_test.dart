import 'package:flutter_hbb/common/remoteplay_directory.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('sendPowerCommand rejects missing token, deviceId, or invalid action',
      () async {
    final noToken = await RemotePlayDirectoryClient.sendPowerCommand(
      token: '',
      deviceId: '10000001',
      action: 'restart',
    );
    expect(noToken.ok, isFalse);

    final noTarget = await RemotePlayDirectoryClient.sendPowerCommand(
      token: 'tok',
      deviceId: '   ',
      action: 'shutdown',
    );
    expect(noTarget.ok, isFalse);

    final badAction = await RemotePlayDirectoryClient.sendPowerCommand(
      token: 'tok',
      deviceId: '10000001',
      action: 'sleep',
    );
    expect(badAction.ok, isFalse);
  });
}
