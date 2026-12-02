import 'package:flutter_hbb/common/widgets/remoteplay_workspace.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  RemotePlayNetwork status({
    String server = 'relay.example.org:21116',
    bool loaded = true,
    bool paused = false,
    int state = 0,
    bool overdue = false,
    bool? localServiceAvailable,
  }) =>
      RemotePlayNetwork.resolve(
        loaded: loaded,
        server: server,
        paused: paused,
        state: state,
        overdue: overdue,
        localServiceAvailable: localServiceAvailable,
      );

  test('missing and public servers are never reported as registering', () {
    expect(status(loaded: false), RemotePlayNetwork.loading);
    for (final address in [
      '',
      'public',
      'rs-ny.rustdesk.com:21116',
      'rustdesk.com.'
    ]) {
      expect(status(server: address, state: 1), RemotePlayNetwork.unconfigured);
    }
  });

  test('only a reply marks registration ready', () {
    expect(status(), RemotePlayNetwork.registering);
    expect(status(overdue: true), RemotePlayNetwork.unavailable);
    expect(status(state: -1), RemotePlayNetwork.unavailable);
    expect(status(state: 1, overdue: true), RemotePlayNetwork.ready);
    expect(status(state: 1, paused: true), RemotePlayNetwork.paused);
  });

  test('a local service error is distinct from a registration timeout', () {
    expect(status(state: -1, localServiceAvailable: false),
        RemotePlayNetwork.localServiceUnavailable);
    expect(status(state: -1, localServiceAvailable: true),
        RemotePlayNetwork.unavailable);
    expect(status(paused: true, localServiceAvailable: false),
        RemotePlayNetwork.paused);
  });
}
