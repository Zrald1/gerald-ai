import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/capture_volume_guard.dart';

/// Fake native side of the `gerald/capture_volume` channel: records every
/// `ensure_capture_volume` call and answers with a canned map or an error.
class _FakeChannel {
  _FakeChannel() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, _handle);
  }

  static const MethodChannel channel = MethodChannel(
    CaptureVolumeGuard.channelName,
  );

  final List<MethodCall> calls = <MethodCall>[];
  Map<String, Object?>? reply = <String, Object?>{
    'ok': true,
    'device': 'Microphone (UGREEN Camera Audio)',
    'muted_before': false,
    'scalar_before': 0.30,
    'scalar_after': 0.80,
    'changed': true,
    'error': '',
  };
  Object? failure;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call);
    final error = failure;
    if (error != null) throw error;
    return reply;
  }

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeChannel fake;
  late Duration now;

  CaptureVolumeGuard buildGuard() => CaptureVolumeGuard(
    monotonic: () => now,
  );

  setUp(() {
    fake = _FakeChannel();
    now = Duration.zero;
  });

  tearDown(() {
    fake.dispose();
  });

  group('CaptureVolumeGuard', () {
    test('sends the floor/target args and returns the native reply', () async {
      final guard = buildGuard();
      final reply = await guard.ensure();

      expect(fake.calls, hasLength(1));
      expect(fake.calls.single.method, 'ensure_capture_volume');
      expect(fake.calls.single.arguments, <String, Object?>{
        'floor': CaptureVolumeGuard.defaultFloor,
        'target': CaptureVolumeGuard.defaultTarget,
      });
      expect(reply, isNotNull);
      expect(reply!['ok'], isTrue);
      expect(reply['device'], 'Microphone (UGREEN Camera Audio)');
      expect(reply['scalar_before'], 0.30);
      expect(reply['scalar_after'], 0.80);
      expect(reply['changed'], isTrue);
    });

    test('forwards caller-supplied floor/target overrides', () async {
      final guard = buildGuard();
      await guard.ensure(floor: 0.55, target: 0.65);
      expect(fake.calls.single.arguments, <String, Object?>{
        'floor': 0.55,
        'target': 0.65,
      });
    });

    test('rate limits to one native call per 20 s', () async {
      final guard = buildGuard();
      await guard.ensure();
      expect(fake.calls, hasLength(1));

      // 19.999 s later: still inside the window, no second call.
      now = const Duration(seconds: 19, milliseconds: 999);
      final cached = await guard.ensure();
      expect(fake.calls, hasLength(1), reason: 'rate limited');
      expect(cached, isNotNull, reason: 'the cached reply is reused');
      expect(guard.callCount, 1);

      // Exactly 20 s after the first call: allowed again.
      now = const Duration(seconds: 20);
      await guard.ensure();
      expect(fake.calls, hasLength(2));
      expect(guard.callCount, 2);

      // A third call inside the new window is suppressed again.
      now = const Duration(seconds: 39);
      await guard.ensure();
      expect(fake.calls, hasLength(2));
    });

    test('a channel error is swallowed and reported as null', () async {
      fake.failure = PlatformException(code: 'boom', message: 'no COM');
      final guard = buildGuard();

      final reply = await guard.ensure();
      expect(reply, isNull, reason: 'never throws, never propagates');
      expect(fake.calls, hasLength(1));
    });

    test('a missing plugin (MissingPluginException) is swallowed', () async {
      fake.failure = MissingPluginException('no runner handler');
      final guard = buildGuard();
      expect(await guard.ensure(), isNull);
    });

    test('a non-map reply is treated as a failure', () async {
      fake.reply = null;
      final guard = buildGuard();
      expect(await guard.ensure(), isNull);
    });

    test('a native ok:false reply is returned verbatim, not thrown', () async {
      fake.reply = <String, Object?>{
        'ok': false,
        'device': '',
        'muted_before': false,
        'scalar_before': 0.0,
        'scalar_after': 0.0,
        'changed': false,
        'error': 'no_default_endpoint',
      };
      final guard = buildGuard();
      final reply = await guard.ensure();
      expect(reply, isNotNull);
      expect(reply!['ok'], isFalse);
      expect(reply['error'], 'no_default_endpoint');
    });

    test('the rate-limit window is measured on the injected clock', () async {
      final guard = buildGuard();
      await guard.ensure();
      // A clock that never advances never re-invokes.
      for (var i = 0; i < 5; i++) {
        await guard.ensure();
      }
      expect(fake.calls, hasLength(1));

      guard.reset();
      await guard.ensure();
      expect(fake.calls, hasLength(2));
    });
  });
}
