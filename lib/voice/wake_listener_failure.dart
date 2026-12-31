/// Why the always-on wake-word listener failed, split by what the voice
/// controller is allowed to do about it.
///
/// A microphone that is busy (a call app holds the endpoint in WASAPI exclusive
/// mode, or the endpoint was removed) fails with [capture]: that is transient
/// by nature, so the controller retries and rotates input devices. A missing
/// asset or a broken ONNX session fails with [model]: retrying is pointless, so
/// the controller latches the failure until the user edits the settings.
enum WakeListenerFailureKind {
  /// Retryable: the microphone could not be opened or the stream died.
  capture,

  /// Fatal: the wake models/assets/session could not be loaded.
  model,
}

/// Which step of a listener start produced a failure.
class WakeListenerPhase {
  const WakeListenerPhase._();

  /// Asset install, manifest resolution or ONNX session/spotter creation.
  static const String modelLoad = 'model_load';

  /// `startPcm16Stream` (the capture endpoint could not be opened).
  static const String open = 'open';

  /// The audio stream errored after it was opened.
  static const String stream = 'stream';

  /// The stream opened but delivered digital silence for the whole liveness
  /// window, so the endpoint is effectively dead.
  static const String streamSilence = 'stream_silence';
}

/// One classified wake-listener failure.
///
/// [kind] drives the controller policy; [phase] is for diagnostics/tests;
/// [message] is the same human-readable text surfaced through
/// `WakeWordService.lastError`.
class WakeListenerFailure {
  const WakeListenerFailure({
    required this.kind,
    required this.phase,
    required this.message,
  });

  /// Capture failures are retryable; model failures are fatal.
  final WakeListenerFailureKind kind;

  /// Where the failure happened; one of the [WakeListenerPhase] constants.
  final String phase;

  /// Human-readable description (never audio content or user data).
  final String message;

  /// A retryable capture failure.
  static WakeListenerFailure capture(String phase, String message) =>
      WakeListenerFailure(
        kind: WakeListenerFailureKind.capture,
        phase: phase,
        message: message,
      );

  /// A fatal model/asset failure.
  static WakeListenerFailure model(String phase, String message) =>
      WakeListenerFailure(
        kind: WakeListenerFailureKind.model,
        phase: phase,
        message: message,
      );

  @override
  String toString() => 'WakeListenerFailure(${kind.name}, $phase: $message)';
}
