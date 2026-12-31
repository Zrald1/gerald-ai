/// Streaming wake-word feature pipeline, ported from `9zax/wakekit`
/// (Apache-2.0) `flutter/lib/src/pipeline.dart`; see `assets/wakeword/NOTICE`.
///
/// Single-stage only: Gerald ships one trained head per wake phrase, so the
/// upstream dual-stage confirm branch is deliberately not ported. The three
/// ONNX model calls are injected as [ModelRunner]s so this class is
/// unit-testable without any ONNX Runtime; the adapter in
/// `wake_word_service.dart` owns the sessions.
library;

import 'dart:typed_data';

/// Runs one ONNX session: [input] reshaped to [shape], returns the flattened
/// output.
typedef ModelRunner =
    Future<List<double>> Function(Float32List input, List<int> shape);

/// Dart port of `resampleLinear` in wakekit's `src/index.ts`. Fine for speech
/// features, not for playback: each call resamples independently, so there is
/// no inter-chunk phase carry. Gerald's microphone is already 16 kHz, so this
/// is a guard for non-16 kHz test/import audio only.
Float32List resampleLinear(Float32List input, int inRate, int outRate) {
  if (inRate == outRate || inRate <= 0 || outRate <= 0) return input;
  final ratio = inRate / outRate;
  final out = Float32List((input.length / ratio).round());
  for (var i = 0; i < out.length; i++) {
    final pos = i * ratio;
    final idx = pos.floor();
    final frac = pos - idx;
    final a = idx < input.length ? input[idx] : 0.0;
    final b = idx + 1 < input.length ? input[idx + 1] : 0.0;
    out[i] = a + frac * (b - a);
  }
  return out;
}

/// One wake-word scoring pipeline: mel frames -> embeddings -> head score.
class WakekitPipeline {
  WakekitPipeline({
    required this.runMel,
    required this.runEmb,
    required this.runHead,
    required this.embWin,
    required this.threshold,
    this.onHit,
    this.onScore,
    this.onError,
  });

  // openWakeWord's fixed feature geometry — properties of the two frozen
  // models, not tunables.
  /// 80 ms @ 16 kHz: exactly 8 mel frames in, exactly 1 embedding out.
  static const int step = 1280;

  /// melspectrogram.onnx eats 3 hops at its window edge.
  static const int pad = 480;

  /// Mel frames the embedding model consumes at once.
  static const int melWin = 76;

  /// Mel bins per frame.
  static const int melBins = 32;

  /// Embedding vector length.
  static const int embDim = 96;

  /// 16 kHz — the rate the frozen models were trained at.
  static const int sampleRate = 16000;

  /// Re-scoring happens every 80 ms, so one spoken word crosses the bar many
  /// times in a row. Long enough to cover the utterance, short enough that a
  /// genuine second call still lands.
  static const int refractoryMs = 1500;

  /// ~2 s. A stalled device can fall behind ONNX Runtime long enough for the
  /// backlog to grow without bound; dropping the oldest audio costs at most a
  /// missed word.
  static const int backlogCap = 32000;

  final ModelRunner runMel;
  final ModelRunner runEmb;
  final ModelRunner runHead;

  /// Embeddings the trained head expects — read off the head's own input
  /// shape (see `wakekit_onnx_shape.dart`), not hardcoded.
  final int embWin;

  double threshold;

  /// A score crossed [threshold] outside the refractory window.
  void Function(double score)? onHit;

  /// Every scored step's raw head score (diagnostics / tests).
  void Function(double score, double atMs)? onScore;

  /// A model call threw mid-stream; the pipeline tears itself down.
  void Function(Object error)? onError;

  final List<double> _raw = <double>[];
  final List<double> _mel = <double>[];
  final List<double> _emb = <double>[];
  double _clockMs = 0;
  double _lastHitMs = double.negativeInfinity;
  bool _draining = false;

  /// True after a mid-stream inference error or [markDisposed]; further
  /// [feed] calls are no-ops (no auto-recovery — reload the head).
  bool disposed = false;

  /// Complete mel steps decoded so far — diagnostics only.
  int steps = 0;

  /// Un-drained backlog length; test-only proof that [backlogCap] holds.
  int get debugRawLength => _raw.length;

  /// Current pipeline clock in audio-consumed milliseconds.
  double get clockMs => _clockMs;

  /// Drop feature buffers and the clock so the next stream scores like a
  /// fresh `eval.mjs` run. Sessions stay loaded — this is not [disposed].
  void resetStream() {
    if (disposed) return;
    _raw.clear();
    _mel.clear();
    _emb.clear();
    _clockMs = 0;
    _lastHitMs = double.negativeInfinity;
    steps = 0;
  }

  /// Permanently stop scoring (model unload / mid-stream error).
  void markDisposed() {
    disposed = true;
  }

  /// Feed 16 kHz mono float samples and drain every complete step before
  /// returning. Gerald's service already serializes decode calls, so this is
  /// a plain await instead of upstream's fire-and-forget pump; the backlog cap
  /// stays as a sanity bound.
  Future<void> feed(Float32List samples) async {
    if (disposed || samples.isEmpty) return;
    _raw.addAll(samples);
    if (_raw.length > backlogCap) {
      _raw.removeRange(0, _raw.length - backlogCap);
    }
    await _drain();
  }

  Future<void> _drain() async {
    if (_draining || disposed) return;
    _draining = true;
    try {
      while (_raw.length >= step + pad) {
        final window = Float32List.fromList(_raw.sublist(0, step + pad));
        // Keep `pad` samples as the next window's history.
        _raw.removeRange(0, step);
        _clockMs += (step / sampleRate) * 1000;

        final frames = await runMel(window, [1, window.length]);
        // openWakeWord's rescale (utils.py: spec = spec/10 + 2). The embedding
        // model was trained on it — skipping this silently halves accuracy.
        for (final f in frames) {
          _mel.add(f / 10 + 2);
        }
        const melNeed = melWin * melBins;
        if (_mel.length > melNeed) _mel.removeRange(0, _mel.length - melNeed);
        steps++;
        if (_mel.length < melNeed) continue; // still filling the first 760 ms

        final embOut = await runEmb(Float32List.fromList(_mel), [
          1,
          melWin,
          melBins,
          1,
        ]);
        _emb.addAll(embOut);
        final embNeed = embWin * embDim;
        if (_emb.length > embNeed) _emb.removeRange(0, _emb.length - embNeed);
        if (_emb.length < embNeed) continue;

        final headOut = await runHead(Float32List.fromList(_emb), [
          1,
          embWin,
          embDim,
        ]);
        final score = headOut.isEmpty ? 0.0 : headOut[0];
        onScore?.call(score, _clockMs);
        if (score >= threshold && _clockMs - _lastHitMs > refractoryMs) {
          _lastHitMs = _clockMs;
          onHit?.call(score);
        }
      }
    } catch (error) {
      // A run that throws mid-stream would otherwise wedge the pipeline and
      // silently stop detection — tear down instead.
      disposed = true;
      onError?.call(error);
    } finally {
      _draining = false;
    }
  }
}
