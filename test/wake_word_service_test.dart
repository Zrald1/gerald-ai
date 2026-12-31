import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show ByteData;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/microphone_capture_service.dart';
import 'package:gerald_overlay/voice/pcm_chunker.dart';
import 'package:gerald_overlay/voice/wake_word_service.dart';
import 'package:gerald_overlay/voice/wakekit_pipeline.dart';
import 'package:record/record.dart' show InputDevice;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PCM16 to Float32 conversion', () {
    Uint8List pcm(List<int> shorts) {
      final data = ByteData(shorts.length * 2);
      for (var i = 0; i < shorts.length; i++) {
        data.setInt16(i * 2, shorts[i], Endian.little);
      }
      return data.buffer.asUint8List();
    }

    test('converts known samples to normalized floats', () {
      final samples = pcm16ToFloat32(pcm([0, 16384, -16384, 32767, -32768]));
      expect(samples, hasLength(5));
      expect(samples[0], 0.0);
      expect(samples[1], closeTo(0.5, 1e-6));
      expect(samples[2], closeTo(-0.5, 1e-6));
      expect(samples[3], closeTo(32767 / 32768.0, 1e-6));
      expect(samples[4], -1.0);
    });

    test('empty input yields no samples', () {
      expect(pcm16ToFloat32(Uint8List(0)), isEmpty);
    });

    test('carries an odd trailing byte into the next chunk', () {
      final converter = Pcm16ToFloat32();
      // 3 bytes: one full sample (0x0100 = 256) plus the low byte of the next.
      final first = converter.convert(Uint8List.fromList([0x00, 0x01, 0x00]));
      expect(first, hasLength(1));
      expect(first[0], closeTo(256 / 32768.0, 1e-6));

      // Remaining high byte 0x02 completes 0x0200 = 512, then one more sample.
      final second = converter.convert(Uint8List.fromList([0x02, 0x00, 0x04]));
      expect(second, hasLength(2));
      expect(second[0], closeTo(512 / 32768.0, 1e-6));
      expect(second[1], closeTo(1024 / 32768.0, 1e-6));

      converter.reset();
      final afterReset = converter.convert(Uint8List.fromList([0x05, 0x00, 0x00]));
      expect(afterReset, hasLength(1));
      expect(afterReset[0], closeTo(5 / 32768.0, 1e-6));
    });
  });

  group('wake word labels', () {
    test('normalizes raw keyword labels', () {
      expect(normalizeWakeWordLabel('@gerald'), 'gerald');
      expect(normalizeWakeWordLabel(' @Hey Gerald '), 'hey_gerald');
      expect(normalizeWakeWordLabel('GERALD'), 'gerald');
      expect(normalizeWakeWordLabel('   '), '');
    });

    test('maps persisted phrases onto bundled model ids', () {
      expect(normalizeWakeModelId('gerald'), 'gerald');
      expect(normalizeWakeModelId('Hey Gerald'), 'hey_gerald');
      expect(normalizeWakeModelId('hey gerald'), 'hey_gerald');
      expect(normalizeWakeModelId('unknown'), 'gerald');
    });
  });

  group('wake diagnostics', () {
    test('are enabled in debug/profile test builds and use a bounded interval',
        () {
      // `flutter test` runs in debug mode, so the diagnostics gate is open.
      expect(resolveWakeDiagnostics(), isTrue);
      // Periodic, never per-frame: a bounded chunk interval is in use.
      expect(diagnosticsChunkInterval, inInclusiveRange(25, 50));
    });

    test('log only state/stats and never change listener behavior', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.service.start();
      final events = <String>[];
      final sub = harness.service.detections.listen(events.add);

      // Diagnostics must not alter detection, dedupe or reset behavior.
      for (var i = 0; i < diagnosticsChunkInterval + 1; i++) {
        harness.clock.advance(const Duration(seconds: 5));
        harness.adapter.nextResult = 'gerald';
        harness.mic.emit(harness.frame);
      }
      await pumpEventQueue();

      expect(harness.service.state, WakeListenerState.listening);
      expect(harness.service.lastError, isEmpty);
      expect(events, everyElement('gerald'));
      expect(harness.adapter.resets, greaterThan(0));
      await sub.cancel();
    });
  });

  group('WakeWordConfig', () {
    test('pins the bundled Wakekit layout and sensitivity default', () {
      const config = WakeWordConfig();
      expect(config.modelId, 'gerald');
      expect(config.assetVersion, WakeWordConfig.defaultAssetVersion);
      expect(config.manifestAsset, 'assets/wakeword/manifest.json');
      expect(config.melFile, 'melspectrogram.onnx');
      expect(config.embeddingFile, 'embedding_model.onnx');
      expect(config.assetPath(config.melFile), 'assets/wakeword/melspectrogram.onnx');
      expect(config.sampleRate, PcmChunker.sampleRate);
      expect(config.threshold, closeTo(0.15, 1e-9));
      expect(config.minDetectionGap, const Duration(seconds: 2));
    });

    test('clamps out-of-range sensitivities and normalizes the model id', () {
      expect(const WakeWordConfig(threshold: 2.0).normalized().threshold, 0.9);
      expect(const WakeWordConfig(threshold: -1.0).normalized().threshold, 0.05);
      expect(
        const WakeWordConfig(threshold: double.nan).normalized().threshold,
        WakeWordConfig.defaultThreshold,
      );
      expect(
        const WakeWordConfig(modelId: 'Hey Gerald').normalized().modelId,
        'hey_gerald',
      );
    });

    test('copyWith keeps the manifest-driven layout', () {
      const config = WakeWordConfig();
      final next = config.copyWith(modelId: 'hey_gerald', threshold: 0.4);
      expect(next.modelId, 'hey_gerald');
      expect(next.threshold, 0.4);
      expect(next.manifestAsset, config.manifestAsset);
      expect(next.assetVersion, config.assetVersion);
    });
  });

  group('FlutterWakeWordAssetInstaller', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('gerald_wakeword_test_');
    });

    tearDown(() async {
      if (temp.existsSync()) await temp.delete(recursive: true);
    });

    Map<String, List<int>> assetBytes() {
      final manifest = utf8.encode(
        jsonEncode(<Map<String, Object>>[
          <String, Object>{
            'id': 'gerald',
            'label': 'Gerald',
            'lang': 'en',
            'file': 'gerald.onnx',
            'threshold': 0.971,
          },
          <String, Object>{
            'id': 'hey_gerald',
            'label': 'Hey Gerald',
            'lang': 'en',
            'file': 'hey_gerald.onnx',
            'threshold': 0.955,
          },
        ]),
      );
      return {
        'assets/wakeword/manifest.json': manifest,
        'assets/wakeword/melspectrogram.onnx': <int>[1, 2, 3, 4],
        'assets/wakeword/embedding_model.onnx': <int>[5, 6, 7],
        'assets/wakeword/gerald.onnx': <int>[8, 9, 10, 11],
        'assets/wakeword/hey_gerald.onnx': <int>[12, 13],
      };
    }

    test('extracts manifest, shared models and the selected head', () async {
      final assets = assetBytes();
      var loads = 0;
      final installer = FlutterWakeWordAssetInstaller(
        environment: {'GERALD_WAKE_WORD_DIR': temp.path},
        assetLoader: (key) async {
          loads++;
          final bytes = assets[key];
          if (bytes == null) throw StateError('missing asset $key');
          return ByteData.sublistView(Uint8List.fromList(bytes));
        },
      );

      final result = await installer.ensureInstalled(const WakeWordConfig());
      // manifest + mel + embedding + the selected head.
      expect(loads, 4);
      expect(result.modelId, 'gerald');
      expect(result.model.threshold, closeTo(0.971, 1e-9));
      expect(result.head, endsWith('gerald.onnx'));
      expect(result.mel, endsWith('melspectrogram.onnx'));
      expect(result.embedding, endsWith('embedding_model.onnx'));
      expect(result.manifest, endsWith('manifest.json'));
      expect(
        result.head,
        contains(WakeWordConfig.defaultAssetVersion),
        reason: 'extracted under the versioned directory',
      );
      expect(File(result.head).readAsBytesSync(), <int>[8, 9, 10, 11]);
      expect(File(result.mel).lengthSync(), 4);

      // Second call re-reads only the manifest to resolve the entry; unchanged
      // files are not rewritten.
      final headBefore = File(result.head).statSync().modified;
      loads = 0;
      final again = await installer.ensureInstalled(const WakeWordConfig());
      expect(again.head, result.head);
      expect(loads, 4, reason: 'reads for size compare, no rewrites');
      expect(File(result.head).statSync().modified, headBefore);
    });

    test('resolves the selected model id to its own head', () async {
      final assets = assetBytes();
      final installer = FlutterWakeWordAssetInstaller(
        environment: {'GERALD_WAKE_WORD_DIR': temp.path},
        assetLoader: (key) async => ByteData.sublistView(
          Uint8List.fromList(assets[key] ?? const <int>[]),
        ),
      );

      final result = await installer.ensureInstalled(
        const WakeWordConfig(modelId: 'hey_gerald'),
      );
      expect(result.modelId, 'hey_gerald');
      expect(result.head, endsWith('hey_gerald.onnx'));
      expect(result.model.threshold, closeTo(0.955, 1e-9));
    });

    test('an unknown model id throws StateError', () async {
      final assets = assetBytes();
      final installer = FlutterWakeWordAssetInstaller(
        environment: {'GERALD_WAKE_WORD_DIR': temp.path},
        assetLoader: (key) async => ByteData.sublistView(
          Uint8List.fromList(assets[key] ?? const <int>[]),
        ),
      );
      await expectLater(
        installer.ensureInstalled(const WakeWordConfig(modelId: 'nobody')),
        throwsA(isA<StateError>()),
      );
    });

    test('an invalid manifest throws StateError', () async {
      final assets = assetBytes()..['assets/wakeword/manifest.json'] = utf8.encode('{');
      final installer = FlutterWakeWordAssetInstaller(
        environment: {'GERALD_WAKE_WORD_DIR': temp.path},
        assetLoader: (key) async => ByteData.sublistView(
          Uint8List.fromList(assets[key] ?? const <int>[]),
        ),
      );
      await expectLater(
        installer.ensureInstalled(const WakeWordConfig()),
        throwsA(isA<StateError>()),
      );
    });

    test('prunes stale version directories', () async {
      final assets = assetBytes();
      final installer = FlutterWakeWordAssetInstaller(
        environment: {'GERALD_WAKE_WORD_DIR': temp.path},
        assetLoader: (key) async => ByteData.sublistView(
          Uint8List.fromList(assets[key] ?? const <int>[]),
        ),
      );
      final stale = Directory('${temp.path}${Platform.pathSeparator}old-version');
      await stale.create(recursive: true);
      await File('${stale.path}${Platform.pathSeparator}stale.bin')
          .writeAsBytes(<int>[1]);

      await installer.ensureInstalled(const WakeWordConfig());
      expect(stale.existsSync(), isFalse);
    });
  });

  group('WakekitWakeWordService', () {
    late _Harness harness;

    setUp(() {
      harness = _Harness();
    });

    tearDown(() async {
      await harness.dispose();
    });

    test('concurrent start() calls share one start', () async {
      final first = harness.service.start();
      final second = harness.service.start();
      expect(identical(first, second), isTrue);
      await Future.wait([first, second]);
      expect(harness.installer.installs, 1);
      expect(harness.adapter.initializes, 1);
      expect(harness.adapter.spotters, 1);
      expect(harness.mic.starts, 1);
      expect(harness.service.isRunning, isTrue);
      expect(harness.service.state, WakeListenerState.listening);
      expect(harness.service.lastError, isEmpty);
    });

    test('permission failure becomes lastError without throwing', () async {
      harness.mic.failure = StateError(
        'Microphone permission is unavailable. Enable microphone access for '
        'Gerald in Windows Privacy settings.',
      );
      await harness.service.start();
      expect(harness.service.isRunning, isFalse);
      expect(harness.service.state, WakeListenerState.failed);
      expect(harness.service.lastError, contains('Microphone permission'));
    });

    test('installer failure becomes lastError without creating a spotter',
        () async {
      harness.installer.failure = StateError('disk full');
      await harness.service.start();
      expect(harness.service.isRunning, isFalse);
      expect(harness.service.state, WakeListenerState.failed);
      expect(harness.service.lastError, contains('disk full'));
      expect(harness.adapter.spotters, 0);
    });

    test('scripted keyword emits one normalized event and resets', () async {
      await harness.service.start();
      final events = <String>[];
      final sub = harness.service.detections.listen(events.add);

      harness.adapter.nextResult = 'gerald';
      harness.mic.emit(harness.frame);
      await pumpEventQueue();

      expect(events, ['gerald']);
      expect(harness.adapter.resets, 1);
      expect(harness.adapter.acceptSamples.single, hasLength(800));
      expect(harness.adapter.sampleRates.single, PcmChunker.sampleRate);

      // Inside the detection gap: a fresh result is suppressed (still reset).
      harness.adapter.nextResult = 'gerald';
      harness.clock.advance(const Duration(milliseconds: 500));
      harness.mic.emit(harness.frame);
      await pumpEventQueue();
      expect(events, ['gerald']);
      expect(harness.adapter.resets, 2);

      // After the gap the next keyword is emitted again.
      harness.clock.advance(const Duration(seconds: 2));
      harness.adapter.nextResult = 'hey_gerald';
      harness.mic.emit(harness.frame);
      await pumpEventQueue();
      expect(events, ['gerald', 'hey_gerald']);

      // Empty results never emit and never reset.
      final resetsBefore = harness.adapter.resets;
      harness.adapter.nextResult = '';
      harness.mic.emit(harness.frame);
      await pumpEventQueue();
      expect(events, ['gerald', 'hey_gerald']);
      expect(harness.adapter.resets, resetsBefore);

      await sub.cancel();
    });

    test('a hit only clears the pending result, never the feature buffers',
        () async {
      await harness.service.start();
      harness.adapter.nextResult = 'gerald';
      harness.mic.emit(harness.frame);
      await pumpEventQueue();

      // The service calls `reset()` (pending hit only); `resetStream()` is for
      // start/stop/reload so a hit never deafens the detector for ~2 s.
      expect(harness.adapter.resets, 1);
      expect(harness.adapter.streamResets, 0);
      expect(harness.adapter.resets, greaterThan(harness.adapter.streamResets));
    });

    test('stop() stops the microphone and blocks later events', () async {
      await harness.service.start();
      final events = <String>[];
      final sub = harness.service.detections.listen(events.add);

      harness.clock.advance(const Duration(seconds: 5));
      harness.adapter.nextResult = 'gerald';
      harness.mic.emit(harness.frame);
      await pumpEventQueue();
      expect(events, ['gerald']);

      await harness.service.stop();
      expect(harness.mic.stops, 1);
      expect(harness.service.isRunning, isFalse);
      expect(harness.service.state, WakeListenerState.off);
      // Sessions survive stop so the next start reuses the loaded head.
      expect(harness.adapter.destroys, 0);

      // Emitting on the (cancelled) mic stream must not produce detections.
      harness.clock.advance(const Duration(seconds: 5));
      harness.mic.emit(harness.frame);
      await pumpEventQueue();
      expect(events, ['gerald']);

      // Idempotent stop.
      await harness.service.stop();
      await sub.cancel();
    });

    test('stop() during a pending start does not hang or open a mic', () async {
      harness.installer.gate = Completer<void>();
      final start = harness.service.start();
      await harness.installer.entered.future;
      expect(harness.service.state, WakeListenerState.starting);

      final stop = harness.service.stop();
      harness.installer.gate!.complete();
      await Future.wait([start, stop]).timeout(const Duration(seconds: 5));

      // No microphone session may be opened after stop() raced the start.
      expect(harness.mic.starts, 0);
      expect(harness.service.isRunning, isFalse);
      expect(harness.service.state, anyOf(WakeListenerState.off, WakeListenerState.suspended));
    });

    test('restart after stop reuses the loaded head and reopens the mic',
        () async {
      await harness.service.start();
      await harness.service.stop();
      await harness.service.start();
      expect(harness.adapter.spotters, 1);
      expect(harness.adapter.destroys, 0);
      expect(harness.mic.starts, 2);
      expect(harness.service.isRunning, isTrue);
      // A fresh stream flushes the feature buffers of the previous session.
      expect(harness.adapter.streamResets, 1);
    });

    test('dispose() frees the sessions and closes detections', () async {
      await harness.service.start();
      final done = harness.service.detections.toList();
      await harness.service.dispose();
      expect(harness.adapter.destroys, 1);
      expect(harness.mic.stops, greaterThanOrEqualTo(1));
      expect(harness.mic.disposes, 1);
      expect(harness.service.isRunning, isFalse);
      expect(harness.service.state, WakeListenerState.off);
      expect(await done, isEmpty);

      // Idempotent and inert after disposal: nothing is re-created, except the
      // microphone may be stop()ped defensively (never started or disposed).
      final startsBefore = harness.mic.starts;
      await harness.service.dispose();
      await harness.service.start();
      expect(harness.mic.starts, startsBefore);
      expect(harness.mic.disposes, 1);
      expect(harness.adapter.destroys, 1);
      expect(harness.adapter.spotters, 1);
    });

    test('runtime decode errors surface as failed state', () async {
      await harness.service.start();
      harness.adapter.pollFailure = StateError('decode blew up');
      harness.mic.emit(harness.frame);
      await pumpEventQueue();
      expect(harness.service.isRunning, isFalse);
      expect(harness.service.state, WakeListenerState.failed);
      expect(harness.service.lastError, contains('decode blew up'));
    });

    test('a failed head surfaces as failed state', () async {
      await harness.service.start();
      harness.adapter.feedFailure = StateError('onnx blew up');
      harness.mic.emit(harness.frame);
      await pumpEventQueue();
      expect(harness.service.isRunning, isFalse);
      expect(harness.service.state, WakeListenerState.failed);
      expect(harness.service.lastError, contains('onnx blew up'));
    });

    test('updateConfig applies the sensitivity on the next start', () async {
      harness.service.updateConfig(const WakeWordConfig(threshold: 5.0));
      await harness.service.start();
      expect(harness.adapter.configs.single.threshold, 0.9);
    });

    test('switching the wake phrase reloads the head and destroys the old one',
        () async {
      await harness.service.start();
      expect(harness.adapter.spotters, 1);
      expect(harness.adapter.configs.single.modelId, 'gerald');

      await harness.service.stop();
      harness.service.updateConfig(
        const WakeWordConfig(modelId: 'hey_gerald'),
      );
      await harness.service.start();

      expect(harness.adapter.configs.last.modelId, 'hey_gerald');
      expect(harness.adapter.spotters, 2);
      expect(
        harness.adapter.destroys,
        1,
        reason: 'the previous head must be closed before the new one loads',
      );
      expect(harness.adapter.loadedModelId, 'hey_gerald');
      expect(harness.service.isRunning, isTrue);
    });

    test('updateConfig with a new modelId while running reloads the head',
        () async {
      await harness.service.start();
      expect(harness.adapter.spotters, 1);
      expect(harness.adapter.loadedModelId, 'gerald');

      // No stop(): the phrase switch happens while the listener is decoding.
      harness.service.updateConfig(
        const WakeWordConfig(modelId: 'hey_gerald'),
      );
      await pumpEventQueue();

      expect(harness.adapter.spotters, 2);
      expect(harness.adapter.destroys, 1);
      expect(harness.adapter.loadedModelId, 'hey_gerald');
      expect(harness.service.isRunning, isTrue);
      expect(harness.service.state, WakeListenerState.listening);
      expect(harness.service.lastError, isEmpty);

      // Same id again is a no-op: no extra reload.
      harness.service.updateConfig(
        const WakeWordConfig(modelId: 'hey_gerald'),
      );
      await pumpEventQueue();
      expect(harness.adapter.spotters, 2);

      // A sensitivity-only change keeps the loaded head.
      harness.service.updateConfig(
        const WakeWordConfig(modelId: 'hey_gerald', threshold: 0.5),
      );
      await pumpEventQueue();
      expect(harness.adapter.spotters, 2);
    });

    test('a failed head reload lands in failed/lastError', () async {
      await harness.service.start();
      await harness.service.stop();
      harness.adapter.createFailure = StateError('bad head');
      harness.service.updateConfig(const WakeWordConfig(modelId: 'hey_gerald'));
      await harness.service.start();
      expect(harness.service.state, WakeListenerState.failed);
      expect(harness.service.lastError, contains('bad head'));
      expect(harness.service.isRunning, isFalse);
    });
  });

  group('WakekitKeywordSpotterAdapter (fake runners, no ONNX Runtime)', () {
    // Fake runners stand in for the three ONNX sessions; `readBytes` supplies
    // a head whose `dim[1]` is 2 so the pipeline warms up in 12 steps.
    WakekitKeywordSpotterAdapter adapterWith({
      required double score,
      int embWin = 2,
      List<String>? paths,
    }) {
      return WakekitKeywordSpotterAdapter(
        readBytesOverride: (path) async {
          paths?.add(path);
          return _headBytesWithWindow(embWin);
        },
        melRunnerOverride: (Float32List input, List<int> shape) async =>
            List<double>.filled(8 * WakekitPipeline.melBins, 0),
        embRunnerOverride: (Float32List input, List<int> shape) async =>
            List<double>.filled(WakekitPipeline.embDim, 0.25),
        headRunnerOverride: (Float32List input, List<int> shape) async =>
            <double>[score],
      );
    }

    WakeWordAssets assetsFor(double threshold) => WakeWordAssets(
      manifest: 'manifest.json',
      mel: 'melspectrogram.onnx',
      embedding: 'embedding_model.onnx',
      head: 'gerald.onnx',
      model: WakeWordModel(
        id: 'gerald',
        label: 'Gerald',
        lang: 'en',
        file: 'gerald.onnx',
        threshold: threshold,
      ),
    );

    test('maps the persisted sensitivity onto the manifest threshold',
        () async {
      final adapter = adapterWith(score: 0.1);
      await adapter.initialize();
      await adapter.createSpotter(
        const WakeWordConfig(threshold: 0.25),
        assetsFor(0.971),
      );
      expect(adapter.appliedThreshold, closeTo(0.971, 1e-9));

      await adapter.createSpotter(
        const WakeWordConfig(threshold: 0.4),
        assetsFor(0.971),
      );
      expect(adapter.appliedThreshold, closeTo(0.995, 1e-9), reason: 'clamped');

      await adapter.createSpotter(
        const WakeWordConfig(threshold: 0.05),
        assetsFor(0.6),
      );
      expect(adapter.appliedThreshold, closeTo(0.5, 1e-9), reason: 'clamped');
      await adapter.destroy();
    });

    test('reports the loaded model id once per hit, then nothing', () async {
      final adapter = adapterWith(score: 0.99);
      await adapter.initialize();
      await adapter.createSpotter(const WakeWordConfig(), assetsFor(0.9));
      expect(adapter.loadedModelId, 'gerald');

      // 10 steps fill the mel ring, 2 more fill embWin=2.
      for (var i = 0; i < 13; i++) {
        await adapter.acceptWaveform(
          Float32List(WakekitPipeline.step),
          16000,
        );
      }
      expect(await adapter.pollKeyword(), 'gerald');
      expect(await adapter.pollKeyword(), '', reason: 'reported once only');
      expect(adapter.takePeakScore(), closeTo(0.99, 1e-9));
      expect(adapter.takePeakScore(), 0, reason: 'peak resets after a read');
    });

    test('reset keeps the feature buffers; resetStream flushes them', () async {
      final adapter = adapterWith(score: 0.99);
      await adapter.initialize();
      await adapter.createSpotter(const WakeWordConfig(), assetsFor(0.9));
      for (var i = 0; i < 13; i++) {
        await adapter.acceptWaveform(Float32List(WakekitPipeline.step), 16000);
      }
      final stepsBefore = adapter.decodedSteps;
      expect(stepsBefore, greaterThan(0));

      // `reset()` only clears the pending hit (no deaf ~2 s warm-up).
      await adapter.reset();
      expect(await adapter.pollKeyword(), '');
      expect(adapter.decodedSteps, stepsBefore);

      // `resetStream()` is the buffer flush (start/stop/reload).
      await adapter.resetStream();
      expect(adapter.decodedSteps, 0);
    });

    test('resamples non-16 kHz input and ignores audio when destroyed',
        () async {
      final adapter = adapterWith(score: 0.99);
      await adapter.initialize();
      await adapter.createSpotter(const WakeWordConfig(), assetsFor(0.9));
      // 32 kHz input is resampled down to 16 kHz before feeding.
      for (var i = 0; i < 13; i++) {
        await adapter.acceptWaveform(
          Float32List(WakekitPipeline.step * 2),
          32000,
        );
      }
      expect(await adapter.pollKeyword(), 'gerald');

      await adapter.destroy();
      expect(adapter.loadedModelId, isEmpty);
      expect(adapter.failed, isFalse);
      // Idempotent, and a destroyed adapter ignores further audio.
      await adapter.destroy();
      await adapter.acceptWaveform(Float32List(WakekitPipeline.step), 16000);
      expect(await adapter.pollKeyword(), '');
    });

    test('a throwing runner marks the adapter failed', () async {
      final adapter = WakekitKeywordSpotterAdapter(
        readBytesOverride: (path) async => _headBytesWithWindow(2),
        melRunnerOverride: (Float32List input, List<int> shape) async =>
            List<double>.filled(8 * WakekitPipeline.melBins, 0),
        embRunnerOverride: (Float32List input, List<int> shape) async =>
            List<double>.filled(WakekitPipeline.embDim, 0.25),
        headRunnerOverride: (Float32List input, List<int> shape) async =>
            throw StateError('head failed'),
      );
      await adapter.initialize();
      await adapter.createSpotter(const WakeWordConfig(), assetsFor(0.9));
      for (var i = 0; i < 13; i++) {
        await adapter.acceptWaveform(Float32List(WakekitPipeline.step), 16000);
      }
      expect(adapter.failed, isTrue);
      expect(adapter.lastError.toString(), contains('head failed'));
      // No hit is reported from a dead pipeline.
      expect(await adapter.pollKeyword(), '');
    });
  });
}

/// Minimal ONNX ModelProto whose first graph input is `[1, embWin, 96]`, so
/// `readHeadInputWindow` resolves [embWin] the same way it does for a real
/// trained head (see `lib/voice/wakekit_onnx_shape.dart`).
Uint8List _headBytesWithWindow(int embWin) {
  List<int> varint(int value) {
    final out = <int>[];
    var v = value;
    while (v >= 0x80) {
      out.add((v & 0x7f) | 0x80);
      v >>= 7;
    }
    out.add(v & 0x7f);
    return out;
  }

  List<int> fieldBytes(int field, List<int> payload) => [
    ...varint((field << 3) | 2),
    ...varint(payload.length),
    ...payload,
  ];
  List<int> fieldVarint(int field, int value) => [
    ...varint(field << 3),
    ...varint(value),
  ];

  // Dimension: dim_value = field 1 (varint).
  final dimBatch = fieldVarint(1, 1);
  final dimWin = fieldVarint(1, embWin);
  final dimEmb = fieldVarint(1, 96);
  // TensorShapeProto.dim = field 1 (repeated, length-delimited).
  final shape = <int>[
    ...fieldBytes(1, dimBatch),
    ...fieldBytes(1, dimWin),
    ...fieldBytes(1, dimEmb),
  ];
  // TypeProto.Tensor.shape = field 2.
  final tensor = fieldBytes(2, shape);
  // TypeProto.tensor_type = field 1.
  final type = fieldBytes(1, tensor);
  // ValueInfoProto.type = field 2.
  final valueInfo = fieldBytes(2, type);
  // GraphProto.input = field 11 (repeated).
  final graph = fieldBytes(11, valueInfo);
  // ModelProto.graph = field 7.
  return Uint8List.fromList(fieldBytes(7, graph));
}

class _Harness {
  _Harness() {
    service = WakekitWakeWordService(
      microphone: mic,
      installer: installer,
      adapter: adapter,
      clock: () => clock.now,
    );
  }

  final _FakeMicrophone mic = _FakeMicrophone();
  final _FakeInstaller installer = _FakeInstaller();
  final _FakeAdapter adapter = _FakeAdapter();
  final _FakeClock clock = _FakeClock();
  late final WakekitWakeWordService service;

  Uint8List get frame => Uint8List(PcmChunker.defaultFrameBytes);

  Future<void> dispose() async {
    await service.dispose();
  }
}

class _FakeClock {
  DateTime now = DateTime(2026, 1, 1, 12);

  void advance(Duration delta) => now = now.add(delta);
}

class _FakeMicrophone implements MicrophoneCaptureService {
  final StreamController<Uint8List> _controller =
      StreamController<Uint8List>.broadcast();
  int starts = 0;
  int stops = 0;
  int disposes = 0;
  int enumerations = 0;
  Object? failure;
  Object? enumerateFailure;
  List<InputDevice> devices = const <InputDevice>[];
  final List<String?> requestedDeviceIds = <String?>[];

  void emit(Uint8List bytes) => _controller.add(bytes);

  @override
  Future<Stream<Uint8List>> startPcm16Stream({InputDevice? device}) async {
    starts++;
    requestedDeviceIds.add(device?.id);
    final error = failure;
    if (error != null) throw error;
    return _controller.stream;
  }

  @override
  Future<List<InputDevice>> availableInputDevices() async {
    enumerations++;
    final error = enumerateFailure;
    if (error != null) throw error;
    return devices;
  }

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<void> dispose() async {
    disposes++;
  }
}

class _FakeInstaller implements WakeWordAssetInstaller {
  int installs = 0;
  Object? failure;
  Completer<void>? gate;
  final Completer<void> entered = Completer<void>();

  static const WakeWordModel _gerald = WakeWordModel(
    id: 'gerald',
    label: 'Gerald',
    lang: 'en',
    file: 'gerald.onnx',
    threshold: 0.971,
  );
  static const WakeWordModel _heyGerald = WakeWordModel(
    id: 'hey_gerald',
    label: 'Hey Gerald',
    lang: 'en',
    file: 'hey_gerald.onnx',
    threshold: 0.955,
  );

  @override
  Future<WakeWordAssets> ensureInstalled(WakeWordConfig config) async {
    installs++;
    if (!entered.isCompleted) entered.complete();
    final pending = gate;
    if (pending != null) await pending.future;
    final error = failure;
    if (error != null) throw error;
    final model = config.modelId == 'hey_gerald' ? _heyGerald : _gerald;
    return WakeWordAssets(
      manifest: 'manifest.json',
      mel: 'melspectrogram.onnx',
      embedding: 'embedding_model.onnx',
      head: model.file,
      model: model,
    );
  }
}

class _FakeAdapter implements KeywordSpotterAdapter {
  int initializes = 0;
  int spotters = 0;
  int resets = 0;
  int streamResets = 0;
  int destroys = 0;
  String nextResult = '';
  Object? pollFailure;
  Object? feedFailure;
  Object? createFailure;
  bool _failed = false;
  Object? _lastError;
  String _loadedModelId = '';
  double _peakScore = 0;
  final List<WakeWordConfig> configs = [];
  final List<Float32List> acceptSamples = [];
  final List<int> sampleRates = [];

  @override
  String get loadedModelId => _loadedModelId;

  @override
  bool get failed => _failed;

  @override
  Object? get lastError => _lastError;

  @override
  double takePeakScore() {
    final peak = _peakScore;
    _peakScore = 0;
    return peak;
  }

  @override
  Future<void> initialize() async {
    initializes++;
  }

  @override
  Future<void> createSpotter(WakeWordConfig config, WakeWordAssets assets) async {
    spotters++;
    configs.add(config);
    final error = createFailure;
    if (error != null) {
      _failed = true;
      _lastError = error;
      throw error;
    }
    _failed = false;
    _lastError = null;
    _loadedModelId = assets.modelId;
  }

  @override
  Future<void> acceptWaveform(Float32List samples, int sampleRate) async {
    acceptSamples.add(samples);
    sampleRates.add(sampleRate);
    final error = feedFailure;
    if (error != null) {
      _failed = true;
      _lastError = error;
      throw error;
    }
    _peakScore = 0.42;
  }

  @override
  Future<String> pollKeyword() async {
    final error = pollFailure;
    if (error != null) throw error;
    final result = nextResult;
    nextResult = '';
    return result;
  }

  @override
  Future<void> reset() async {
    resets++;
  }

  @override
  Future<void> resetStream() async {
    streamResets++;
  }

  @override
  Future<void> destroy() async {
    destroys++;
    _loadedModelId = '';
    _failed = false;
    _lastError = null;
  }
}
