import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  String fakeTr(String key) => {
        'Privacy mode': '隐私模式',
        'Enter privacy mode': '进入隐私模式',
        'Exit privacy mode': '退出隐私模式',
        'Peer exit': '被控端退出',
        'Turned off': '退出',
      }[key] ?? key;

  test('normal privacy screen transitions use compact toast text', () {
    expect(
      formatPrivacyModeToastMessage('Enter privacy mode', fakeTr),
      '进入隐私模式',
    );
    expect(
      formatPrivacyModeToastMessage('Exit privacy mode', fakeTr),
      '退出隐私模式',
    );
    expect(
      formatPrivacyModeToastMessage('Peer exit', fakeTr),
      '隐私模式: 被控端退出',
    );
    expect(
      formatPrivacyModeToastMessage('Turned off', fakeTr),
      '隐私模式: 退出',
    );
  });

  test('privacy screen failures still fall through to error dialog', () {
    expect(formatPrivacyModeToastMessage('Unsupported', fakeTr), isNull);
    expect(formatPrivacyModeToastMessage('Peer denied', fakeTr), isNull);
    expect(formatPrivacyModeToastMessage('Failed', fakeTr), isNull);
    expect(formatPrivacyModeToastMessage('Failed to turn off', fakeTr), isNull);
  });
}
