import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show MethodChannel;

import 'viewport_hit_mask.dart';

/// Pushes the viewport hit mask to the Windows runner.
///
/// The runner's `WM_NCHITTEST` handler answers every mouse move from the mask
/// it was last given, so this is a **push** protocol: the native lookup stays
/// O(shapes) with no channel round trip, and Dart only sends a message when the
/// mask actually changed ([push] dedupes with [ViewportHitMask.sameAs]).
///
/// The whole mechanism is best effort: on a non-Windows host, or when no runner
/// handler is registered (tests, `flutter run -d chrome`), the call is caught
/// and logged, and the window keeps today's behavior (everything clickable).
class ViewportHitMaskService {
  ViewportHitMaskService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  /// Runner channel hosting [methodName].
  static const String channelName = 'gerald/viewport_hit_mask';

  /// Native method name.
  static const String methodName = 'set_hit_mask';

  final MethodChannel _channel;

  ViewportHitMask _last = ViewportHitMask.disabled;
  bool _hasSent = false;

  /// Number of native messages actually sent (diagnostics/tests).
  int get pushCount => _pushCount;
  int _pushCount = 0;

  /// The mask the runner is believed to hold.
  ViewportHitMask get current => _last;

  /// Sends [mask] to the runner unless it equals the last one sent.
  ///
  /// Never throws and never awaits the reply mid-frame: the returned future
  /// completes when the runner has acknowledged (or failed), and callers are
  /// free to ignore it.
  Future<void> push(ViewportHitMask mask) async {
    if (_hasSent && mask.sameAs(_last)) return;
    _hasSent = true;
    _last = mask;
    _pushCount++;
    try {
      await _channel.invokeMethod<Object?>(methodName, mask.toPayload());
    } catch (error) {
      // Missing runner handler (non-Windows, tests): leave the window fully
      // clickable, which is the pre-feature behavior.
      debugPrint('Gerald hit mask: unavailable: $error');
    }
  }

  /// Resets the mask to "everything clickable" and forgets what was sent.
  Future<void> clear() async {
    await push(ViewportHitMask.disabled);
  }

  /// Drops the dedupe state so the next [push] always reaches the runner (used
  /// after the runner restarted or a window was re-created).
  void reset() {
    _hasSent = false;
    _last = ViewportHitMask.disabled;
  }
}
