// Manifest parsing and threshold-mapping tests for the Wakekit bundle.
//
// Pure parsing/threshold logic: no ONNX Runtime, no Flutter bindings beyond
// the test harness. The shipped `assets/wakeword/manifest.json` is also
// parsed here so a bundle/manifest drift fails loudly.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/wakeword_manifest.dart';

const String _fixture = '''
[
  {
    "id": "gerald",
    "label": "Gerald",
    "lang": "en",
    "file": "gerald.onnx",
    "threshold": 0.971,
    "note": "synthetic",
    "eval": {
      "voices": 2,
      "posClips": 40,
      "negClips": 154,
      "recall": 1.0,
      "falseFiresPerMin": 9.02
    }
  },
  {
    "id": "hey_gerald",
    "label": "Hey Gerald",
    "lang": "en",
    "file": "hey_gerald.onnx",
    "threshold": 0.955
  }
]
''';

void main() {
  group('parseWakeWordManifest', () {
    test('parses a two-entry manifest', () {
      final models = parseWakeWordManifest(_fixture);
      expect(models, hasLength(2));
      final gerald = models.first;
      expect(gerald.id, 'gerald');
      expect(gerald.label, 'Gerald');
      expect(gerald.lang, 'en');
      expect(gerald.file, 'gerald.onnx');
      expect(gerald.threshold, closeTo(0.971, 1e-9));
      expect(gerald.note, 'synthetic');
      expect(gerald.evalResult, isNotNull);
      expect(gerald.evalResult!.voices, 2);
      expect(gerald.evalResult!.posClips, 40);
      expect(gerald.evalResult!.negClips, 154);
      expect(gerald.evalResult!.recall, 1.0);
      expect(gerald.evalResult!.falseFiresPerMin, closeTo(9.02, 1e-9));

      final hey = models.last;
      expect(hey.id, 'hey_gerald');
      expect(hey.threshold, closeTo(0.955, 1e-9));
      expect(hey.evalResult, isNull, reason: 'eval is optional');
    });

    test('findWakeWordModel resolves known ids and returns null otherwise', () {
      final models = parseWakeWordManifest(_fixture);
      expect(findWakeWordModel(models, 'gerald')?.file, 'gerald.onnx');
      expect(findWakeWordModel(models, 'hey_gerald')?.file, 'hey_gerald.onnx');
      expect(findWakeWordModel(models, 'unknown'), isNull);
    });

    test('rejects malformed manifests with FormatException', () {
      expect(() => parseWakeWordManifest('{'), throwsA(isA<FormatException>()));
      expect(() => parseWakeWordManifest('{}'), throwsA(isA<FormatException>()));
      expect(() => parseWakeWordManifest('[]'), throwsA(isA<FormatException>()));
      // Missing file field.
      expect(
        () => parseWakeWordManifest('[{"id":"gerald","label":"G","lang":"en","threshold":0.9}]'),
        throwsA(isA<FormatException>()),
      );
      // Path guidance in the head file is rejected: it must be a bare name.
      expect(
        () => parseWakeWordManifest(
          '[{"id":"gerald","label":"G","lang":"en","file":"../gerald.onnx","threshold":0.9}]',
        ),
        throwsA(isA<FormatException>()),
      );
      // Threshold outside (0, 1].
      expect(
        () => parseWakeWordManifest(
          '[{"id":"gerald","label":"G","lang":"en","file":"gerald.onnx","threshold":0}]',
        ),
        throwsA(isA<FormatException>()),
      );
      // Duplicate ids.
      expect(
        () => parseWakeWordManifest(
          '[{"id":"gerald","label":"G","lang":"en","file":"gerald.onnx","threshold":0.9},'
          '{"id":"gerald","label":"G","lang":"en","file":"gerald.onnx","threshold":0.9}]',
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('parses the shipped bundle manifest', () {
      final text = File('assets/wakeword/manifest.json').readAsStringSync();
      final models = parseWakeWordManifest(text);
      expect(models.map((m) => m.id), unorderedEquals(<String>['gerald', 'hey_gerald']));
      for (final model in models) {
        expect(File('assets/wakeword/${model.file}').existsSync(), isTrue);
        expect(model.threshold, greaterThan(0.5));
        expect(model.threshold, lessThan(0.999));
      }
    });
  });

  group('label and model id normalization', () {
    test('normalizes raw labels', () {
      expect(normalizeWakeWordLabel('@gerald'), 'gerald');
      expect(normalizeWakeWordLabel(' @Hey Gerald '), 'hey_gerald');
      expect(normalizeWakeWordLabel('GERALD'), 'gerald');
      expect(normalizeWakeWordLabel('   '), '');
    });

    test('maps any persisted phrase onto a bundled model id', () {
      expect(normalizeWakeModelId('gerald'), 'gerald');
      expect(normalizeWakeModelId('Gerald'), 'gerald');
      expect(normalizeWakeModelId('hey_gerald'), 'hey_gerald');
      expect(normalizeWakeModelId('Hey Gerald'), 'hey_gerald');
      expect(normalizeWakeModelId('hey gerald'), 'hey_gerald');
      expect(normalizeWakeModelId('hey-gerald'), 'hey_gerald');
      expect(normalizeWakeModelId('Hey Geraldine'), 'gerald');
      expect(normalizeWakeModelId(''), 'gerald');
    });
  });

  group('effectiveWakeThreshold', () {
    test('sensitivity 0.25 maps to the manifest threshold unchanged', () {
      expect(
        effectiveWakeThreshold(modelThreshold: 0.971, sensitivity: 0.25),
        closeTo(0.971, 1e-9),
      );
      expect(
        effectiveWakeThreshold(modelThreshold: 0.955, sensitivity: 0.25),
        closeTo(0.955, 1e-9),
      );
    });

    test('lower sensitivity is more permissive, higher is stricter', () {
      final low = effectiveWakeThreshold(modelThreshold: 0.95, sensitivity: 0.1);
      final mid = effectiveWakeThreshold(modelThreshold: 0.95, sensitivity: 0.25);
      final high = effectiveWakeThreshold(modelThreshold: 0.95, sensitivity: 0.5);
      expect(low, closeTo(0.80, 1e-9));
      expect(mid, closeTo(0.95, 1e-9));
      expect(high, closeTo(0.995, 1e-9), reason: '1.20 clamps to 0.995');
      expect(low, lessThan(mid));
      expect(high, greaterThan(mid));
    });

    test('clamps into the usable band', () {
      expect(
        effectiveWakeThreshold(modelThreshold: 0.6, sensitivity: 0.05),
        0.5,
        reason: '0.6 + 0.05 - 0.25 = 0.40 clamps up to 0.5',
      );
      expect(
        effectiveWakeThreshold(modelThreshold: 0.99, sensitivity: 0.9),
        0.995,
        reason: '1.64 clamps down to 0.995',
      );
    });

    test('NaN sensitivity falls back to the centre', () {
      expect(
        effectiveWakeThreshold(modelThreshold: 0.97, sensitivity: double.nan),
        closeTo(0.97, 1e-9),
      );
    });

    test('works off the shipped manifest thresholds', () {
      final models = parseWakeWordManifest(
        File('assets/wakeword/manifest.json').readAsStringSync(),
      );
      for (final model in models) {
        final applied = effectiveWakeThreshold(
          modelThreshold: model.threshold,
          sensitivity: 0.25,
        );
        expect(applied, closeTo(model.threshold, 1e-9));
        expect(applied, inInclusiveRange(0.5, 0.995));
      }
    });
  });

  group('shipped manifest is wakekit-schema compatible', () {
    test('keeps the fields the upstream Wakekit reader expects', () {
      final raw = jsonDecode(
        File('assets/wakeword/manifest.json').readAsStringSync(),
      ) as List<dynamic>;
      for (final entry in raw) {
        final map = (entry as Map<dynamic, dynamic>).cast<String, dynamic>();
        expect(map['id'], isA<String>());
        expect(map['label'], isA<String>());
        expect(map['lang'], isA<String>());
        expect(map['file'], isA<String>());
        expect(map['threshold'], isA<num>());
      }
    });
  });
}
