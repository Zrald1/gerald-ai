import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show MethodChannel;

/// Best-effort Windows capture-endpoint volume guard.
///
/// The wake word dies when the capture endpoint's Windows volume scalar drops
/// to ~0.30 (peak 0.04, under the noise floor), and something on the machine
/// resets it periodically — a one-shot fix is not enough. This service asks the
/// Windows runner (`ensure_capture_volume`) to un-mute the default capture
/// endpoint and raise its scalar back to [defaultTarget] whenever it is below
/// [defaultFloor].
///
/// It is rate limited to at most one native call per [minInterval] (monotonic)
/// because the wake listener re-starts after every voice turn and COM must not
/// be hammered. Every failure — missing plugin, channel error, malformed reply
/// — is swallowed and logged as `Gerald mic guard: …`; volume assist must never
/// fail the wake listener.
class CaptureVolumeGuard {
  CaptureVolumeGuard({
    MethodChannel? channel,
    Duration Function()? monotonic,
    this.minInterval = const Duration(seconds: 20),
  }) : _channel = channel ?? const MethodChannel(channelName),
       _monotonic = monotonic ?? _stopwatchNow;

  /// Runner channel that hosts `ensure_capture_volume`.
  static const String channelName = 'gerald/capture_volume';

  /// Native method name.
  static const String methodName = 'ensure_capture_volume';

  /// Raise the scalar when it is below this value.
  static const double defaultFloor = 0.70;

  /// Scalar the endpoint is set to when it is below the floor.
  static const double defaultTarget = 0.80;

  /// Minimum spacing between two native calls.
  final Duration minInterval;

  final MethodChannel _channel;
  final Duration Function() _monotonic;

  static final Stopwatch _stopwatch = Stopwatch()..start();
  static Duration _stopwatchNow() => _stopwatch.elapsed;

  Duration? _lastCallAt;

  /// Number of native calls actually made (diagnostics/tests).
  int get callCount => _callCount;
  int _callCount = 0;

  /// Ensures the default capture endpoint is un-muted and above [floor].
  ///
  /// Returns the native reply map (`ok`, `device`, `muted_before`,
  /// `scalar_before`, `scalar_after`, `changed`, `error`), the cached reply
  /// while rate limited, or `null` when the call failed. Never throws.
  Future<Map<String, dynamic>?> ensure({
    double floor = defaultFloor,
    double target = defaultTarget,
  }) async {
    final now = _monotonic();
    final last = _lastCallAt;
    if (last != null && now - last < minInterval) {
      return _lastResult;
    }
    _lastCallAt = now;
    _callCount++;
    try {
      final raw = await _channel.invokeMethod<Object?>(
        methodName,
        <String, Object?>{'floor': floor, 'target': target},
      );
      if (raw is! Map) {
        debugPrint(
          'Gerald mic guard: unexpected reply '
          '${raw == null ? 'null' : raw.runtimeType}',
        );
        _lastResult = null;
        return null;
      }
      final reply = <String, dynamic>{
        for (final entry in raw.entries)
          entry.key.toString(): entry.value,
      };
      _lastResult = reply;
      final ok = reply['ok'] == true;
      if (!ok) {
        debugPrint('Gerald mic guard: native guard failed: ${reply['error']}');
      } else if (reply['changed'] == true) {
        debugPrint(
          'Gerald mic guard: raised "${reply['device']}" '
          'from ${reply['scalar_before']} to ${reply['scalar_after']}'
          '${reply['muted_before'] == true ? ' (un-muted)' : ''}',
        );
      }
      return reply;
    } catch (error) {
      // Missing plugin (non-Windows / tests), channel errors: best effort only.
      debugPrint('Gerald mic guard: unavailable: $error');
      _lastResult = null;
      return null;
    }
  }

  Map<String, dynamic>? _lastResult;

  /// Clears the rate-limit window (tests and a fresh app session).
  void reset() {
    _lastCallAt = null;
    _lastResult = null;
  }
}

/// Process-wide guard shared by the wake listener and the controller's startup
/// call, so both share ONE rate-limit window (one native call per 20 s, never
/// two back-to-back COM round trips).
final CaptureVolumeGuard sharedCaptureVolumeGuard = CaptureVolumeGuard();
