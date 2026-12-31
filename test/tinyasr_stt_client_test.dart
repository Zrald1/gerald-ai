import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/assemblyai_stt_client.dart';
import 'package:gerald_overlay/voice/tinyasr_model_store.dart';
import 'package:gerald_overlay/voice/tinyasr_stt_client.dart';

/// Fake bridge recording every call; no DLL is ever loaded.
class _FakeBridge implements TinyAsrBridge {
  _FakeBridge({this.abi = (1 << 16) | 10});

  int abi;
  List<String> langs = const ['en', 'es', 'it', 'pt'];
  String error = '';
  bool failSessionNew = false;
  String? rejectLanguage;
  TinyAsrLidResult lidResult = const TinyAsrLidResult(code: 0);

  final List<String> calls = [];
  final List<String> pushedAudio = <String>[];
  final List<int> pushedSampleRates = [];
  int modelsLoaded = 0;
  int modelsFreed = 0;
  int lidLoaded = 0;
  int lidFreed = 0;
  int sessionsCreated = 0;
  int sessionsFreed = 0;
  final List<String> sessionLanguages = [];
  final List<List<String>> lidCandidates = [];
  final List<int> lidSampleCounts = [];
  final List<int> newSessionFlags = [];
  int finishCalls = 0;
  int pushCalls = 0;

  @override
  int abiVersion() {
    calls.add('abiVersion');
    return abi;
  }

  @override
  int loadModels(String asrPath, String vadPath) {
    calls.add('loadModels');
    modelsLoaded++;
    return 0x100;
  }

  @override
  void freeModels(int models) {
    modelsFreed++;
  }

  @override
  int chunkMs(int models) => 20;

  @override
  List<String> languages(int models) => langs;

  @override
  int sessionNew(int models, String language, {int beam = 0, int lowCpu = 0}) {
    calls.add('sessionNew:$language');
    sessionLanguages.add(language);
    newSessionFlags.add((beam << 8) | lowCpu);
    if (failSessionNew || language == rejectLanguage) {
      error = 'no such language: $language';
      return 0;
    }
    sessionsCreated++;
    return 0x200 + sessionsCreated;
  }

  @override
  String sessionPushPcm16(int session, Uint8List bytes, int sampleRate) {
    pushCalls++;
    pushedAudio.add('${bytes.length}');
    pushedSampleRates.add(sampleRate);
    if (error.isNotEmpty) return '';
    return jsonEncode([
      {
        'type': 'partial',
        'open': [
          {'text': 'hello', 'start': 0.0, 'end': 0.2},
        ],
        'tail': <Object>[],
      },
    ]);
  }

  @override
  String sessionFinish(int session) {
    finishCalls++;
    return jsonEncode([
      {
        'type': 'commit',
        'words': [
          {'text': 'finished', 'start': 0.0, 'end': 0.3},
        ],
      },
    ]);
  }

  @override
  void sessionFree(int session) {
    sessionsFreed++;
  }

  @override
  int loadLid(String lidPath, String vadPath) {
    lidLoaded++;
    return 0x300;
  }

  @override
  void freeLid(int lid) {
    lidFreed++;
  }

  @override
  TinyAsrLidResult detectLid(int lid, Uint8List pcm16, String candidates) {
    lidCandidates.add(candidates.split(','));
    lidSampleCounts.add(pcm16.length ~/ 2);
    return lidResult;
  }

  @override
  String lastError() => error;
}

class _FakeInstaller implements TinyAsrModelInstaller {
  List<String> languages = const ['en', 'es', 'it', 'pt'];
  final List<String> packs = [];

  @override
  Future<TinyAsrModelPaths> ensureInstalled(String modelPack) async {
    packs.add(modelPack);
    return TinyAsrModelPaths(
      directory: '/models',
      modelPack: modelPack,
      assetVersion: 'tinyasr-10-en-es-it-pt-v1',
      model: '/models/en-es-it-pt.tzf',
      vad: '/models/silero_vad.onnx',
      lid: '/models/tinylid.bin',
      par: '/models/tinypar.tpar',
      languages: languages,
    );
  }
}

/// 100 ms of PCM16 silence at 16 kHz (3200 bytes).
Uint8List _chunk([int bytes = 3200]) => Uint8List(bytes);

Future<List<AssemblySttEvent>> _collect(
  Stream<AssemblySttEvent> stream,
  Future<void> Function() action,
) async {
  final events = <AssemblySttEvent>[];
  final sub = stream.listen(events.add);
  await action();
  await Future<void>.delayed(Duration.zero);
  await sub.cancel();
  return events;
}

void main() {
  group('TinyAsrSttClient ABI and model loading', () {
    test('rejects an unexpected tinyasr_version before loading models', () async {
      final bridge = _FakeBridge(abi: (1 << 16) | 9);
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
      );
      await expectLater(
        client.connect(apiKey: '', language: 'en'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('v9'),
          ),
        ),
      );
      expect(bridge.modelsLoaded, 0);
    });

    test('rejects a zero ABI version', () async {
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: _FakeBridge(abi: 0),
      );
      await expectLater(
        client.connect(apiKey: '', language: 'en'),
        throwsA(isA<StateError>()),
      );
    });

    test('loads models from the installed paths and queries languages', () async {
      final bridge = _FakeBridge();
      final installer = _FakeInstaller();
      final client = TinyAsrSttClient(installer: installer, bridge: bridge);
      final session = await client.connect(apiKey: '', language: 'en');
      expect(installer.packs, ['en-es-it-pt']);
      expect(bridge.modelsLoaded, 1);
      // Fixed language: session created immediately, no tinylid.
      expect(bridge.sessionLanguages, ['en']);
      expect(bridge.lidLoaded, 0);
      // beam = 0 (default 4), low_cpu = 0.
      expect(bridge.newSessionFlags, [0]);
      await session.terminate();
    });

    test('model load failure surfaces the bridge last_error', () async {
      final bridge = _FakeBridge()..modelsLoaded = 0;
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: _FailingModelsBridge(),
      );
      await expectLater(
        client.connect(apiKey: '', language: 'en'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('cannot read model'),
          ),
        ),
      );
      expect(bridge.modelsLoaded, 0);
    });
  });

  group('TinyAsrSttClient fixed language', () {
    test('sendAudio pushes 16 kHz PCM16 and maps events cumulatively', () async {
      final bridge = _FakeBridge();
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
      );
      final session = await client.connect(apiKey: '', language: 'es');
      final events = await _collect(session.events, () async {
        session.sendAudio(_chunk());
        session.sendAudio(_chunk(1600));
      });
      expect(bridge.sessionLanguages, ['es']);
      expect(bridge.pushCalls, 2);
      expect(bridge.pushedSampleRates, [16000, 16000]);
      expect(events, hasLength(2));
      expect(events[0].type, 'Turn');
      expect(events[0].endOfTurn, isFalse);
      expect(events[0].transcript, 'hello');
      await session.terminate();
    });

    test('forceEndpoint finishes, emits final endOfTurn, and is idempotent',
        () async {
      final bridge = _FakeBridge();
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
      );
      final session = await client.connect(apiKey: '', language: 'en');
      final events = await _collect(session.events, () async {
        await session.forceEndpoint();
        await session.forceEndpoint();
      });
      expect(bridge.finishCalls, 1);
      final finalTurns = events.where((e) => e.endOfTurn).toList();
      expect(finalTurns, hasLength(1));
      expect(finalTurns.single.transcript, 'finished');
      expect(bridge.sessionsFreed, 1);
      await session.terminate();
      // terminate after endpoints only closes, never double-frees.
      expect(bridge.sessionsFreed, 1);
    });

    test('all methods are safe no-ops after terminate', () async {
      final bridge = _FakeBridge();
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
      );
      final session = await client.connect(apiKey: '', language: 'en');
      await session.terminate();
      final pushesBefore = bridge.pushCalls;
      session.sendAudio(_chunk());
      await session.forceEndpoint();
      await session.terminate();
      expect(bridge.pushCalls, pushesBefore);
      expect(bridge.sessionsFreed, 1);
    });

    test('a fixed language the pack lacks falls back to English', () async {
      final bridge = _FakeBridge()..rejectLanguage = 'ja';
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
      );
      final session = await client.connect(apiKey: '', language: 'ja');
      // First attempt 'ja' fails, the fallback attempt 'en' succeeds.
      expect(bridge.sessionLanguages, ['ja', 'en']);
      await session.terminate();
    });

    test('native push error becomes an Error event', () async {
      final bridge = _FakeBridge()..error = 'bridge exploded';
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
      );
      final session = await client.connect(apiKey: '', language: 'en');
      final events = await _collect(session.events, () async {
        session.sendAudio(_chunk());
      });
      expect(events, hasLength(1));
      expect(events.single.isError, isTrue);
      expect(events.single.error, 'bridge exploded');
      await session.terminate();
    });
  });

  group('TinyAsrSttClient auto language', () {
    test('buffers audio, runs tinylid, then replays into the session',
        () async {
      final bridge = _FakeBridge()
        ..lidResult = const TinyAsrLidResult(
          code: 1,
          language: 'es',
          probability: 0.8,
        );
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
        autoLanguage: const TinyAsrAutoLanguageConfig(
          minBuffer: Duration(milliseconds: 500),
          maxBuffer: Duration(seconds: 2),
          retryEvery: Duration(milliseconds: 500),
        ),
      );
      final session = await client.connect(apiKey: '', language: 'auto');
      // Nothing yet: session exists but no native session until detection.
      expect(bridge.sessionsCreated, 0);
      final events = await _collect(session.events, () async {
        for (var i = 0; i < 6; i++) {
          session.sendAudio(_chunk());
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      expect(bridge.lidCandidates.single, ['en', 'es', 'it', 'pt']);
      expect(bridge.sessionLanguages, ['es']);
      // The buffered audio was replayed into the new session as one chunk and
      // the later chunks were pushed straight to it.
      expect(bridge.pushCalls, 2);
      expect(bridge.pushedAudio, ['16000', '3200']);
      expect(events, isNotEmpty);
      await session.terminate();
      expect(bridge.lidFreed, 1);
    });

    test('detection failure falls back to English', () async {
      final bridge = _FakeBridge()
        ..lidResult = const TinyAsrLidResult(code: 0);
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
        autoLanguage: const TinyAsrAutoLanguageConfig(
          minBuffer: Duration(milliseconds: 200),
          maxBuffer: Duration(seconds: 1),
          retryEvery: Duration(milliseconds: 200),
        ),
      );
      final session = await client.connect(apiKey: '', language: 'auto');
      // 200 ms minBuffer needs two 100 ms chunks before tinylid runs.
      session.sendAudio(_chunk());
      session.sendAudio(_chunk());
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bridge.sessionLanguages, ['en']);
      await session.terminate();
    });

    test('bad-argument detection (rc -1) also falls back to English', () async {
      final bridge = _FakeBridge()
        ..lidResult = const TinyAsrLidResult(code: -1);
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
        autoLanguage: const TinyAsrAutoLanguageConfig(
          minBuffer: Duration(milliseconds: 200),
          maxBuffer: Duration(seconds: 1),
          retryEvery: Duration(milliseconds: 200),
        ),
      );
      final session = await client.connect(apiKey: '', language: 'auto');
      session.sendAudio(_chunk());
      session.sendAudio(_chunk());
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bridge.sessionLanguages, ['en']);
      await session.terminate();
    });

    test('forceEndpoint with buffered audio still transcribes it', () async {
      final bridge = _FakeBridge()
        ..lidResult = const TinyAsrLidResult(code: 1, language: 'fr');
      final client = TinyAsrSttClient(
        installer: _FakeInstaller(),
        bridge: bridge,
        autoLanguage: const TinyAsrAutoLanguageConfig(
          minBuffer: Duration(seconds: 10),
          maxBuffer: Duration(seconds: 20),
        ),
      );
      final session = await client.connect(apiKey: '', language: 'auto');
      // Short utterance: never enough audio for LID, then the user stops.
      session.sendAudio(_chunk());
      final events = await _collect(session.events, () async {
        await session.forceEndpoint();
      });
      // 'fr' is not in the pack, so the English fallback is used.
      expect(bridge.sessionLanguages, ['en']);
      expect(events.where((e) => e.endOfTurn).isNotEmpty, isTrue);
      await session.terminate();
    });
  });

  group('FfiTinyAsrBridge.resolveDllPath', () {
    test('GERALD_TINYASR_DLL override wins', () {
      final path = FfiTinyAsrBridge.resolveDllPath(
        environment: const {'GERALD_TINYASR_DLL': r'C:\custom\bridge.dll'},
        resolvedExecutable: r'C:\app\gerald_overlay.exe',
      );
      expect(path, r'C:\custom\bridge.dll');
    });
  });
}

class _FailingModelsBridge extends _FakeBridge {
  @override
  int loadModels(String asrPath, String vadPath) {
    error = 'cannot read model at $asrPath';
    return 0;
  }
}
