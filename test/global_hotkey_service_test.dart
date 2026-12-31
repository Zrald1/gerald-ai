import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/global_hotkey_service.dart';

/// Simulates a native call arriving on the `gerald/global_hotkeys` channel, the
/// same way the Windows runner invokes `capsLockPressed` / `capsLockReleased` /
/// `settingsPressed` through its MethodChannel.
Future<void> sendNativeCall(String method) async {
  final ByteData message = const StandardMethodCodec()
      .encodeMethodCall(MethodCall(method));
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(GlobalHotkeyService.channelName, message, (
    ByteData? _,
  ) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GlobalHotkeyService native Caps Lock state', () {
    late GlobalHotkeyService service;
    late int settingsPressed;
    late int capsLockPressed;
    late bool physicalProbeState;
    late int physicalProbeCalls;

    setUp(() {
      settingsPressed = 0;
      capsLockPressed = 0;
      physicalProbeState = false;
      physicalProbeCalls = 0;
      service = GlobalHotkeyService(
        physicalKeyState: (int virtualKey) {
          physicalProbeCalls++;
          expect(virtualKey, GlobalHotkeyService.vkCapital);
          return physicalProbeState;
        },
      );
      service.start(
        onSettingsPressed: () => settingsPressed++,
        onCapsLockPressed: () => capsLockPressed++,
      );
    });

    tearDown(() async {
      await service.stop();
    });

    test('capsLockPressed invokes the callback once and marks the key down',
        () async {
      expect(service.isCapsLockDown(), isFalse);

      await sendNativeCall('capsLockPressed');

      expect(capsLockPressed, 1);
      expect(settingsPressed, 0);
      expect(service.isCapsLockDown(), isTrue);
    });

    test('capsLockReleased clears the state without invoking the callback',
        () async {
      await sendNativeCall('capsLockPressed');
      expect(capsLockPressed, 1);

      await sendNativeCall('capsLockReleased');

      expect(capsLockPressed, 1, reason: 'release is not a voice trigger');
      expect(settingsPressed, 0);
      expect(service.isCapsLockDown(), isFalse);
    });

    test('uses the GetAsyncKeyState-style probe before the first native event',
        () async {
      physicalProbeState = true;
      expect(service.isCapsLockDown(), isTrue);
      expect(physicalProbeCalls, 1);

      physicalProbeState = false;
      expect(service.isCapsLockDown(), isFalse);
      expect(physicalProbeCalls, 2);
    });

    test('native state takes precedence over the probe once known', () async {
      // Probe claims the key is held, but the hook has already reported a
      // release, so the native state wins.
      physicalProbeState = true;
      await sendNativeCall('capsLockPressed');
      await sendNativeCall('capsLockReleased');

      final int callsBefore = physicalProbeCalls;
      expect(service.isCapsLockDown(), isFalse);
      expect(physicalProbeCalls, callsBefore,
          reason: 'known native state must not fall back to the probe');

      physicalProbeState = false;
      await sendNativeCall('capsLockPressed');
      expect(service.isCapsLockDown(), isTrue);
      expect(physicalProbeCalls, callsBefore);
    });

    test('press/release/press updates the state and callback each press',
        () async {
      await sendNativeCall('capsLockPressed');
      expect(service.isCapsLockDown(), isTrue);
      expect(capsLockPressed, 1);

      await sendNativeCall('capsLockReleased');
      expect(service.isCapsLockDown(), isFalse);
      expect(capsLockPressed, 1);

      await sendNativeCall('capsLockPressed');
      expect(service.isCapsLockDown(), isTrue);
      expect(capsLockPressed, 2);
    });

    test('settingsPressed still forwards to its own callback', () async {
      await sendNativeCall('settingsPressed');
      expect(settingsPressed, 1);
      expect(capsLockPressed, 0);
    });

    test('stop() clears native tracking and ignores later native calls',
        () async {
      await sendNativeCall('capsLockPressed');
      expect(service.isCapsLockDown(), isTrue);

      await service.stop();
      physicalProbeState = false;
      expect(service.isCapsLockDown(), isFalse,
          reason: 'native tracking is reset on stop');

      await sendNativeCall('capsLockPressed');
      expect(capsLockPressed, 1,
          reason: 'handler detached on stop, so no further triggers');
    });
  });
}
