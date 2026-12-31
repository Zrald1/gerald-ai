// Pipeline geometry/scoring tests for `WakekitPipeline` and
// `wakekit_onnx_shape.dart`. Pure Dart with fake `ModelRunner`s — no ONNX
// Runtime, no microphone, no Flutter bindings beyond the test harness.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/wakekit_onnx_shape.dart';
import 'package:gerald_overlay/voice/wakekit_pipeline.dart';

/// Fake mel runner: emits [frames] × [WakekitPipeline.melBins] values, all
/// [melValue] (so the `v/10+2` rescale is checkable downstream).
ModelRunner _fakeMel({
  required List<double> calls,
  required List<List<int>> shapes,
  double melValue = 0,
  int frames = 8,
}) {
  return (Float32List input, List<int> shape) async {
    calls.add(input.length.toDouble());
    shapes.add(shape);
    return List<double>.filled(frames * WakekitPipeline.melBins, melValue);
  };
}

/// Fake embedding runner: one 96-d embedding per call.
ModelRunner _fakeEmb({
  required List<double> received,
  required List<List<int>> shapes,
}) {
  return (Float32List input, List<int> shape) async {
    received.addAll(input);
    shapes.add(shape);
    return List<double>.filled(WakekitPipeline.embDim, 0.5);
  };
}

/// Fake head runner returning [score] on every call.
ModelRunner _fakeHead({
  required List<List<int>> shapes,
  required double score,
  int? failAtCall,
  List<int>? calls,
}) {
  var count = 0;
  return (Float32List input, List<int> shape) async {
    count++;
    calls?.add(0);
    if (failAtCall != null && count >= failAtCall) {
      throw StateError('head inference failed');
    }
    shapes.add(shape);
    return <double>[score];
  };
}

/// Feeds [chunks] blocks of [WakekitPipeline.step] samples, one awaited feed
/// each (mirrors the service's 50 ms-ish serialized decode loop).
Future<void> _feedSteps(WakekitPipeline pipeline, int chunks) async {
  final chunk = Float32List(WakekitPipeline.step);
  for (var i = 0; i < chunks; i++) {
    await pipeline.feed(chunk);
  }
}

void main() {
  group('Wakekit pipeline geometry', () {
    test('pins the openWakeWord constants', () {
      expect(WakekitPipeline.step, 1280);
      expect(WakekitPipeline.pad, 480);
      expect(WakekitPipeline.melWin, 76);
      expect(WakekitPipeline.melBins, 32);
      expect(WakekitPipeline.embDim, 96);
      expect(WakekitPipeline.refractoryMs, 1500);
      expect(WakekitPipeline.sampleRate, 16000);
      expect(WakekitPipeline.backlogCap, 32000);
    });

    test('mel geometry: 8 frames per step, 76 frames = 10 steps', () async {
      final melCalls = <double>[];
      final melShapes = <List<int>>[];
      final embShapes = <List<int>>[];
      final headShapes = <List<int>>[];

      final pipeline = WakekitPipeline(
        runMel: _fakeMel(calls: melCalls, shapes: melShapes),
        runEmb: _fakeEmb(received: <double>[], shapes: embShapes),
        runHead: _fakeHead(shapes: headShapes, score: 0.0),
        embWin: 16,
        threshold: 0.9,
      );

      // One 50 ms mic chunk alone produces no window at all.
      await pipeline.feed(Float32List(800));
      expect(melCalls, isEmpty);
      expect(pipeline.debugRawLength, 800);

      // A window is `step + pad` = 1760 samples and each window consumes
      // 1280: with N buffered samples the window count is
      // floor((N - 480) / 1280). 800 + 9 * 1280 = 12320 -> 9 windows
      // = 9 * 8 = 72 mel frames (< 76), so no embedding yet.
      await _feedSteps(pipeline, 9);
      expect(pipeline.steps, 9);
      expect(embShapes, isEmpty, reason: '72 mel frames is short of 76');
      expect(melShapes.first, [1, WakekitPipeline.step + WakekitPipeline.pad]);
      expect(melCalls.first, WakekitPipeline.step + WakekitPipeline.pad);

      // One more 1280-sample chunk = 13600 buffered -> 10 windows = 80 mel
      // frames, which fills the 76-frame ring and yields the first embedding
      // with the exact `[1, 76, 32, 1]` shape.
      await _feedSteps(pipeline, 1);
      expect(pipeline.steps, 10);
      expect(embShapes, [
        [1, WakekitPipeline.melWin, WakekitPipeline.melBins, 1],
      ]);
    });

    test('no head call before the mel ring and embWin are both full',
        () async {
      final headCalls = <int>[];
      final headShapes = <List<int>>[];
      final pipeline = WakekitPipeline(
        runMel: _fakeMel(calls: <double>[], shapes: <List<int>>[]),
        runEmb: _fakeEmb(received: <double>[], shapes: <List<int>>[]),
        runHead: _fakeHead(
          shapes: headShapes,
          score: 0.99,
          calls: headCalls,
        ),
        embWin: 16,
        threshold: 0.5,
      );
      // c chunks of 1280 give c - 1 windows, so 25 chunks -> 24 windows:
      // window 10 produces the first embedding, window 24 the 15th — one
      // short of embWin = 16, so the head must still be untouched.
      await _feedSteps(pipeline, 25);
      expect(pipeline.steps, 24);
      expect(headCalls, isEmpty, reason: '15 embeddings is one short of 16');
      // One more window (26 chunks) is the 16th embedding -> first head run.
      await _feedSteps(pipeline, 1);
      expect(pipeline.steps, 25);
      expect(headCalls, hasLength(1));
      expect(headShapes.single, [1, 16, WakekitPipeline.embDim]);
    });

    test('applies the openWakeWord v/10 + 2 mel rescale', () async {
      final embInputs = <double>[];
      final pipeline = WakekitPipeline(
        runMel: _fakeMel(
          calls: <double>[],
          shapes: <List<int>>[],
          melValue: 5,
        ),
        runEmb: _fakeEmb(received: embInputs, shapes: <List<int>>[]),
        runHead: _fakeHead(shapes: <List<int>>[], score: 0.0),
        embWin: 16,
        threshold: 0.9,
      );
      // 11 steps of audio in one block -> 10 windows -> first embedding.
      await pipeline.feed(Float32List(WakekitPipeline.step * 11));
      expect(embInputs, isNotEmpty);
      for (final value in embInputs) {
        expect(value, closeTo(5 / 10 + 2, 1e-9));
      }
    });

    test('threshold crossing fires once; refractory suppresses the next',
        () async {
      final hits = <double>[];
      final pipeline = WakekitPipeline(
        runMel: _fakeMel(calls: <double>[], shapes: <List<int>>[]),
        runEmb: _fakeEmb(received: <double>[], shapes: <List<int>>[]),
        runHead: _fakeHead(shapes: <List<int>>[], score: 0.99),
        embWin: 4,
        threshold: 0.9,
        onHit: hits.add,
      );
      // embWin 4 -> the first head run is at window 13 (10 for the mel ring
      // plus 3 more embeddings). 14 chunks of 1280 give 13 windows.
      await _feedSteps(pipeline, 14);
      expect(pipeline.steps, 13);
      expect(hits, hasLength(1));
      expect(hits.single, closeTo(0.99, 1e-9));

      // The hit landed at window 13 (clock 1040 ms). The 1500 ms refractory
      // keeps window 31 (2480 ms, 1440 ms later) silent and lets window 32
      // (2560 ms, 1520 ms later) fire: 18 more windows stay inside the window.
      await _feedSteps(pipeline, 18);
      expect(pipeline.steps, 31);
      expect(hits, hasLength(1), reason: 'still inside the 1500 ms refractory');
      await _feedSteps(pipeline, 1);
      expect(pipeline.steps, 32);
      expect(hits, hasLength(2));
    });

    test('scores below the threshold never fire', () async {
      final hits = <double>[];
      final pipeline = WakekitPipeline(
        runMel: _fakeMel(calls: <double>[], shapes: <List<int>>[]),
        runEmb: _fakeEmb(received: <double>[], shapes: <List<int>>[]),
        runHead: _fakeHead(shapes: <List<int>>[], score: 0.5),
        embWin: 4,
        threshold: 0.9,
        onHit: hits.add,
      );
      await _feedSteps(pipeline, 40);
      expect(pipeline.steps, 39);
      expect(hits, isEmpty);
    });

    test('a runner error marks the pipeline disposed and reports onError',
        () async {
      final errors = <Object>[];
      final pipeline = WakekitPipeline(
        runMel: _fakeMel(calls: <double>[], shapes: <List<int>>[]),
        runEmb: _fakeEmb(received: <double>[], shapes: <List<int>>[]),
        runHead: _fakeHead(
          shapes: <List<int>>[],
          score: 0.99,
          failAtCall: 1,
        ),
        embWin: 2,
        threshold: 0.9,
        onError: errors.add,
      );
      await _feedSteps(pipeline, 14);
      expect(pipeline.disposed, isTrue);
      expect(errors, hasLength(1));
      expect(errors.single.toString(), contains('head inference failed'));

      // Further feeds are no-ops: no unbounded buffer growth after teardown.
      final before = pipeline.debugRawLength;
      await _feedSteps(pipeline, 3);
      expect(pipeline.debugRawLength, before);
    });

    test('backlog is capped while a drain is in flight', () async {
      final gate = Completer<void>();
      var melCalls = 0;
      final pipeline = WakekitPipeline(
        runMel: (Float32List input, List<int> shape) async {
          melCalls++;
          if (melCalls == 1) await gate.future;
          return List<double>.filled(
            8 * WakekitPipeline.melBins,
            0,
          );
        },
        runEmb: _fakeEmb(received: <double>[], shapes: <List<int>>[]),
        runHead: _fakeHead(shapes: <List<int>>[], score: 0.0),
        embWin: 16,
        threshold: 0.9,
      );

      // First feed starts draining and blocks on the mel runner.
      final first = pipeline.feed(Float32List(WakekitPipeline.step * 2));
      await Future<void>.delayed(Duration.zero);
      expect(melCalls, 1);

      // A second feed while the drain is in flight buffers, but the backlog is
      // capped at 32000 samples (oldest dropped) instead of growing forever.
      await pipeline.feed(Float32List(WakekitPipeline.backlogCap + 5000));
      expect(
        pipeline.debugRawLength,
        lessThanOrEqualTo(WakekitPipeline.backlogCap),
      );

      gate.complete();
      await first;
    });

    test('resetStream clears buffers while keeping the pipeline usable',
        () async {
      final pipeline = WakekitPipeline(
        runMel: _fakeMel(calls: <double>[], shapes: <List<int>>[]),
        runEmb: _fakeEmb(received: <double>[], shapes: <List<int>>[]),
        runHead: _fakeHead(shapes: <List<int>>[], score: 0.0),
        embWin: 16,
        threshold: 0.9,
      );
      await pipeline.feed(Float32List(800));
      expect(pipeline.debugRawLength, 800);
      pipeline.resetStream();
      expect(pipeline.debugRawLength, 0);
      expect(pipeline.steps, 0);
      expect(pipeline.clockMs, 0);
      expect(pipeline.disposed, isFalse);
    });

    test('markDisposed makes further feeds no-ops', () async {
      final pipeline = WakekitPipeline(
        runMel: _fakeMel(calls: <double>[], shapes: <List<int>>[]),
        runEmb: _fakeEmb(received: <double>[], shapes: <List<int>>[]),
        runHead: _fakeHead(shapes: <List<int>>[], score: 0.0),
        embWin: 16,
        threshold: 0.9,
      );
      pipeline.markDisposed();
      await pipeline.feed(Float32List(WakekitPipeline.step * 3));
      expect(pipeline.debugRawLength, 0);
      expect(pipeline.steps, 0);
    });
  });

  group('resampleLinear', () {
    test('is a no-op at the same rate', () {
      final input = Float32List.fromList([0.1, 0.2, 0.3]);
      expect(identical(resampleLinear(input, 16000, 16000), input), isTrue);
    });

    test('downsamples 32 kHz to 16 kHz at half length', () {
      final input = Float32List.fromList(
        List<double>.generate(320, (i) => i / 320),
      );
      final out = resampleLinear(input, 32000, 16000);
      expect(out.length, 160);
      expect(out[0], closeTo(input[0], 1e-6));
    });
  });

  group('readHeadInputWindow', () {
    test('falls back to 16 on garbage bytes', () {
      expect(readHeadInputWindow(Uint8List.fromList([1, 2, 3])), 16);
      expect(readHeadInputWindow(Uint8List(0), fallback: 8), 8);
    });
  });
}
