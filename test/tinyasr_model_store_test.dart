import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/tinyasr_model_store.dart';
import 'package:path/path.dart' as p;

/// Builds a tiny in-memory TinyASR asset bundle (gz payloads + manifest) with
/// real sizes and sha256 hashes so the installer's verification paths run.
class _FakeBundle {
  _FakeBundle() {
    final entries = <Map<String, Object?>>[];
    for (final spec in const [
      ('en-es-it-pt.tzf', 'model-pack'),
      ('silero_vad.onnx', 'vad'),
      ('tinylid.bin', 'lid'),
      ('tinypar.tpar', 'par'),
    ]) {
      final raw = Uint8List.fromList(
        List<int>.generate(64 + spec.$2.length, (i) => (i * 7 + spec.$2.length) % 256),
      );
      final gz = gzip.encode(raw);
      final name = spec.$1;
      final gzName = '$name.gz';
      files['assets/tinyasr/$gzName'] = gz;
      rawBytes[name] = raw;
      entries.add({
        'name': name,
        'file': name,
        'gzName': gzName,
        'kind': spec.$2,
        'required': true,
        'gzBytes': gz.length,
        'rawBytes': raw.length,
        'rawSha256': sha256.convert(raw).toString(),
        'sha256': sha256.convert(raw).toString(),
        'gzSha256': sha256.convert(gz).toString(),
      });
    }
    files['assets/tinyasr/manifest.json'] = utf8.encode(
      jsonEncode({
        'format': 'gerald.tinyasr.assets.v1',
        'tinyasrVersion': 10,
        'assetVersion': 'tinyasr-10-en-es-it-pt-v1',
        'cacheDir': 'tinyasr-10-en-es-it-pt-v1',
        'modelPack': 'en-es-it-pt',
        'languages': ['en', 'es', 'it', 'pt'],
        'entries': entries,
      }),
    );
  }

  final Map<String, List<int>> files = {};
  final Map<String, Uint8List> rawBytes = {};

  Future<ByteData> load(String key) async {
    final bytes = files[key];
    if (bytes == null) throw StateError('missing asset $key');
    return ByteData.sublistView(Uint8List.fromList(bytes));
  }
}

void main() {
  late _FakeBundle bundle;
  late Directory temp;

  setUp(() {
    bundle = _FakeBundle();
    temp = Directory.systemTemp.createTempSync('gerald_tinyasr_store_');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
  });

  FlutterTinyAsrModelInstaller installer({
    Map<String, String>? environment,
    Directory? rootOverride,
    Future<ByteData> Function(String key)? assetLoader,
  }) {
    return FlutterTinyAsrModelInstaller(
      environment: environment ?? const <String, String>{},
      rootOverride: rootOverride,
      assetLoader: assetLoader ?? bundle.load,
    );
  }

  group('FlutterTinyAsrModelInstaller', () {
    test('gunzips bundled assets into the versioned cache directory', () async {
      final paths = await installer(rootOverride: temp).ensureInstalled('en-es-it-pt');

      final versionDir = p.join(temp.path, 'tinyasr-10-en-es-it-pt-v1');
      expect(paths.directory, versionDir);
      expect(paths.assetVersion, 'tinyasr-10-en-es-it-pt-v1');
      expect(paths.languages, ['en', 'es', 'it', 'pt']);
      expect(paths.model, p.join(versionDir, 'en-es-it-pt.tzf'));
      expect(paths.vad, p.join(versionDir, 'silero_vad.onnx'));
      expect(paths.lid, p.join(versionDir, 'tinylid.bin'));
      expect(paths.par, p.join(versionDir, 'tinypar.tpar'));

      for (final entry in bundle.rawBytes.entries) {
        final file = File(p.join(versionDir, entry.key));
        expect(file.existsSync(), isTrue, reason: entry.key);
        expect(file.readAsBytesSync(), entry.value);
      }
      // No temp files linger.
      expect(
        Directory(versionDir)
            .listSync()
            .where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );
    });

    test('second call rewrites nothing when files already verify', () async {
      final first = installer(rootOverride: temp);
      await first.ensureInstalled('en-es-it-pt');
      final modelFile = File(p.join(first.cacheDirectoryFor('tinyasr-10-en-es-it-pt-v1').path, 'en-es-it-pt.tzf'));
      final before = modelFile.statSync().modified;

      // If the loader were called for the model, this would blow up.
      final second = FlutterTinyAsrModelInstaller(
        environment: const <String, String>{},
        rootOverride: temp,
        assetLoader: (key) async {
          if (key.endsWith('.gz')) {
            throw StateError('should not re-decompress $key');
          }
          return bundle.load(key);
        },
      );
      final paths = await second.ensureInstalled('en-es-it-pt');
      expect(paths.model, modelFile.path);
      expect(modelFile.statSync().modified, before);
    });

    test('sha256 mismatch throws naming the file', () async {
      // Corrupt the bundled model's hash expectation in the manifest.
      final manifest = jsonDecode(
        utf8.decode(bundle.files['assets/tinyasr/manifest.json']!),
      ) as Map<String, dynamic>;
      for (final entry in manifest['entries'] as List) {
        if ((entry as Map)['name'] == 'en-es-it-pt.tzf') {
          entry['rawSha256'] = 'a' * 64;
          entry['sha256'] = 'a' * 64;
        }
      }
      bundle.files['assets/tinyasr/manifest.json'] =
          utf8.encode(jsonEncode(manifest));

      await expectLater(
        installer(rootOverride: temp).ensureInstalled('en-es-it-pt'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('en-es-it-pt.tzf'),
          ),
        ),
      );
    });

    test('raw byte size mismatch throws naming the file', () async {
      final manifest = jsonDecode(
        utf8.decode(bundle.files['assets/tinyasr/manifest.json']!),
      ) as Map<String, dynamic>;
      for (final entry in manifest['entries'] as List) {
        if ((entry as Map)['name'] == 'tinylid.bin') {
          entry['rawBytes'] = 123456789;
        }
      }
      bundle.files['assets/tinyasr/manifest.json'] =
          utf8.encode(jsonEncode(manifest));

      await expectLater(
        installer(rootOverride: temp).ensureInstalled('en-es-it-pt'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('tinylid.bin'),
          ),
        ),
      );
    });

    test('GERALD_TINYASR_MODEL_DIR override wins over LOCALAPPDATA', () async {
      final overrideDir = Directory(p.join(temp.path, 'override'))
        ..createSync(recursive: true);
      final localAppData = Directory(p.join(temp.path, 'localappdata'))
        ..createSync(recursive: true);
      final inst = installer(
        environment: {
          'GERALD_TINYASR_MODEL_DIR': overrideDir.path,
          'LOCALAPPDATA': localAppData.path,
        },
      );
      expect(inst.resolveRoot().path, overrideDir.path);

      // With pre-extracted raw files in the override dir they are used as-is.
      for (final entry in bundle.rawBytes.entries) {
        File(p.join(overrideDir.path, entry.key)).writeAsBytesSync(entry.value);
      }
      final paths = await inst.ensureInstalled('en-es-it-pt');
      expect(paths.directory, overrideDir.path);
      expect(paths.model, p.join(overrideDir.path, 'en-es-it-pt.tzf'));
      expect(
        File(p.join(overrideDir.path, 'en-es-it-pt.tzf')).readAsBytesSync(),
        bundle.rawBytes['en-es-it-pt.tzf'],
      );
    });

    test('LOCALAPPDATA is used when the override is unset', () {
      final localAppData = p.join(temp.path, 'localappdata');
      final inst = installer(environment: {'LOCALAPPDATA': localAppData});
      expect(inst.resolveRoot().path, p.join(localAppData, 'Gerald', 'tinyasr'));
      expect(
        inst.cacheDirectoryFor('tinyasr-10-en-es-it-pt-v1').path,
        p.join(localAppData, 'Gerald', 'tinyasr', 'tinyasr-10-en-es-it-pt-v1'),
      );
    });

    test('missing bundled asset throws a clear StateError', () async {
      bundle.files.remove('assets/tinyasr/silero_vad.onnx.gz');
      // A loader that fails like rootBundle does for an unbundled asset.
      final inst = installer(
        rootOverride: temp,
        assetLoader: (key) async {
          final bytes = bundle.files[key];
          if (bytes == null) {
            throw FlutterError('Unable to load asset: $key');
          }
          return ByteData.sublistView(Uint8List.fromList(bytes));
        },
      );
      await expectLater(
        inst.ensureInstalled('en-es-it-pt'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('silero_vad.onnx.gz'),
          ),
        ),
      );
    });

    test('a non-bundled pack name is rejected', () async {
      await expectLater(
        installer(rootOverride: temp).ensureInstalled('ja'),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('TinyAsrAssetManifest.parse', () {
    test('rejects a wrong format and accepts the real manifest shape', () {
      expect(
        () => TinyAsrAssetManifest.parse(
          jsonEncode({'format': 'other', 'assetVersion': 'x', 'entries': []}),
        ),
        throwsA(isA<FormatException>()),
      );
      final manifest = TinyAsrAssetManifest.parse(
        utf8.decode(bundle.files['assets/tinyasr/manifest.json']!),
      );
      expect(manifest.assetVersion, 'tinyasr-10-en-es-it-pt-v1');
      expect(manifest.languages, ['en', 'es', 'it', 'pt']);
      expect(manifest.entryByKind('model-pack')!.name, 'en-es-it-pt.tzf');
    });
  });
}
