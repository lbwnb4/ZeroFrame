import 'package:flutter_hbb/common/wireless_display_mode.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WirelessDisplaySpec', () {
    test('desktop preserves native 1080p and 2.5K resolutions', () {
      final fhd = WirelessDisplaySpec.forLocalScreen(
        physicalWidth: 1920,
        physicalHeight: 1080,
        shortestLogicalSide: 1080,
        isDesktopDevice: true,
      );
      expect(fhd.width, 1920);
      expect(fhd.height, 1080);
      expect(fhd.hz, 120);

      final qhd = WirelessDisplaySpec.forLocalScreen(
        physicalWidth: 2560,
        physicalHeight: 1600,
        shortestLogicalSide: 1600,
        isDesktopDevice: true,
        targetHz: 144,
      );
      expect(qhd.width, 2560);
      expect(qhd.height, 1600);
      expect(qhd.hz, 144);
    });

    test('phone scales long edge to 1920 while preserving exact aspect ratio', () {
      final phoneLandscape = WirelessDisplaySpec.forLocalScreen(
        physicalWidth: 2400,
        physicalHeight: 1080,
        shortestLogicalSide: 393,
        isDesktopDevice: false,
      );
      expect(phoneLandscape.width, 1920);
      expect(phoneLandscape.height, 864);
      expect(phoneLandscape.width % 8, 0);
      expect(phoneLandscape.height % 8, 0);

      final phonePortrait = WirelessDisplaySpec.forLocalScreen(
        physicalWidth: 1080,
        physicalHeight: 2400,
        shortestLogicalSide: 393,
        isDesktopDevice: false,
      );
      expect(phonePortrait.width, 864);
      expect(phonePortrait.height, 1920);
    });

    test('tablet allows up to 2560 long edge', () {
      final tablet = WirelessDisplaySpec.forLocalScreen(
        physicalWidth: 2560,
        physicalHeight: 1600,
        shortestLogicalSide: 800,
        isDesktopDevice: false,
      );
      expect(tablet.width, 2560);
      expect(tablet.height, 1600);
    });

    test('encodeRequest matches Rust decode_extra_display_request bit layout', () {
      const spec = WirelessDisplaySpec(width: 2560, height: 1600, hz: 120);
      final packed = spec.encodeRequest();
      expect(packed & kExtraDisplayCustomFlag, kExtraDisplayCustomFlag);
      expect(((packed >> 21) & 0x1FF) * 8, 2560);
      expect(((packed >> 12) & 0x1FF) * 8, 1600);
      expect((packed >> 4) & 0xFF, 120);
    });
  });

  group('findNewSecondaryDisplayIndex', () {
    Display makeDisp(double x, double y, int w, int h) {
      final d = Display();
      d.x = x;
      d.y = y;
      d.width = w;
      d.height = h;
      return d;
    }

    test('prefers newly added non-primary display matching target size', () {
      final displays = [
        makeDisp(0, 0, 2560, 1440),
        makeDisp(2560, 0, 1920, 1080),
        makeDisp(4480, 0, 1920, 864),
      ];
      expect(
        findNewSecondaryDisplayIndex(
          displays: displays,
          primaryIdx: 0,
          targetWidth: 1920,
          targetHeight: 864,
        ),
        2,
      );
    });

    test('works even when primary display is not at index 0', () {
      final displays = [
        makeDisp(1920, 0, 1920, 1080),
        makeDisp(0, 0, 2560, 1440),
      ];
      expect(
        findNewSecondaryDisplayIndex(
          displays: displays,
          primaryIdx: 1,
          targetWidth: 1920,
          targetHeight: 1080,
        ),
        0,
      );
    });
  });
}
