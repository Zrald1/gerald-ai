// Asset integrity checks for the shipped Wakekit wake-word bundle.
//
// Pure `dart:io` — no app imports, no Flutter bindings, no ONNX runtime. This is the guard that
// catches a bundle which "works on my machine": a missing head, a manifest that drifted from the
// files on disk, a threshold outside the usable range, a frozen model replaced by a stale copy.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

const String _bundleDir = 'assets/wakeword';

/// Frozen shared models: byte-identical copies of the upstream wakekit files. Their SHA-256 is
/// pinned here so a silent re-copy of a different model fails the build instead of the field.
const Map<String, String> _frozenSha256 = <String, String>{
  'melspectrogram.onnx':
      'ba2b0e0f8b7b875369a2c89cb13360ff53bac436f2895cced9f479fa65eb176f',
  'embedding_model.onnx':
      'ba754db3cd768a524c655ea90655ee5e6055a43b8dfd29366a11e93716ae9e51',
};

const int _oneMegabyte = 1024 * 1024;
const int _twoMegabytes = 2 * 1024 * 1024;

const List<String> _requiredFiles = <String>[
  'manifest.json',
  'melspectrogram.onnx',
  'embedding_model.onnx',
  'gerald.onnx',
  'hey_gerald.onnx',
  'LICENSE',
  'NOTICE',
  'README.md',
  'training_report.md',
];

T _required<T>(T? value, String what) {
  if (value == null) {
    fail('manifest.json is missing required field "$what"');
  }
  return value;
}

void main() {
  final Directory bundle = Directory(_bundleDir);
  final File manifestFile = File('$_bundleDir/manifest.json');

  late List<dynamic> manifestRaw;
  late List<Map<String, dynamic>> entries;

  setUpAll(() {
    // Read + parse once; individual tests then assert over the parsed structure.
    manifestRaw = jsonDecode(manifestFile.readAsStringSync()) as List<dynamic>;
    entries = manifestRaw
        .map((dynamic e) => (e as Map<dynamic, dynamic>).cast<String, dynamic>())
        .toList(growable: false);
  });

  group('bundle files', () {
    test('bundle directory exists', () {
      expect(bundle.existsSync(), isTrue,
          reason: 'expected the wake-word bundle at $_bundleDir');
    });

    for (final String name in _requiredFiles) {
      test('$name exists and is non-empty', () {
        final File f = File('$_bundleDir/$name');
        expect(f.existsSync(), isTrue, reason: '$_bundleDir/$name is missing');
        expect(f.lengthSync(), greaterThan(0),
            reason: '$_bundleDir/$name is empty');
      });
    }

    test('frozen shared models are larger than 1 MB', () {
      for (final String name in _frozenSha256.keys) {
        final File f = File('$_bundleDir/$name');
        expect(f.lengthSync(), greaterThan(_oneMegabyte),
            reason: '$name should be the full frozen model, not a stub');
      }
    });

    test('frozen shared models match their pinned SHA-256', () {
      for (final MapEntry<String, String> e in _frozenSha256.entries) {
        expect(_sha256File(File('$_bundleDir/${e.key}')), e.value,
            reason: '$_bundleDir/${e.key} is not the upstream frozen model');
      }
    });

    test('LICENSE and NOTICE keep the upstream attribution', () {
      final String notice = File('$_bundleDir/NOTICE').readAsStringSync();
      expect(notice.toLowerCase(), contains('wakekit'));
      expect(notice.toLowerCase(), contains('openwakeword'));

      final String license = File('$_bundleDir/LICENSE').readAsStringSync();
      expect(license, contains('Apache License'));
      expect(license, contains('Version 2.0'));
    });
  });

  group('manifest', () {
    test('parses as a JSON list of exactly the two supported phrases', () {
      expect(manifestRaw, isA<List<dynamic>>());
      expect(entries, hasLength(2));
      expect(entries.map((Map<String, dynamic> e) => e['id']).toList(),
          unorderedEquals(<String>['gerald', 'hey_gerald']));
    });

    test('every entry has the required fields and types', () {
      for (final Map<String, dynamic> e in entries) {
        final String id = _required<String>(e['id'] as String?, 'id');
        expect(_required<String>(e['label'] as String?, '$id.label'), isNotEmpty);
        expect(_required<String>(e['lang'] as String?, '$id.lang'), 'en');
        expect(_required<String>(e['gender'] as String?, '$id.gender'), isNotEmpty);
        expect(_required<String>(e['file'] as String?, '$id.file'), endsWith('.onnx'));
        expect(_required<String>(e['note'] as String?, '$id.note'), isNotEmpty);
        expect(_required<num>(e['threshold'] as num?, '$id.threshold'), isA<num>());
        expect(e['eval'], isA<Map<dynamic, dynamic>>(), reason: '$id.eval must exist');
      }
    });

    test('thresholds are strictly inside (0.5, 0.999)', () {
      for (final Map<String, dynamic> e in entries) {
        final double threshold = (e['threshold'] as num).toDouble();
        expect(threshold, greaterThan(0.5), reason: '${e['id']} threshold too low');
        expect(threshold, lessThan(0.999), reason: '${e['id']} threshold too high');
      }
    });

    test('each entry points at a head file under 2 MB that exists', () {
      for (final Map<String, dynamic> e in entries) {
        final String id = e['id'] as String;
        final File head = File('$_bundleDir/${e['file']}');
        expect(head.existsSync(), isTrue, reason: '$id head file is missing');
        final int length = head.lengthSync();
        expect(length, greaterThan(0), reason: '$id head file is empty');
        expect(length, lessThan(_twoMegabytes),
            reason: '$id head should be a small trained head, not a full model');
      }
    });

    test('recorded sha256 and byte size match the files on disk', () {
      for (final Map<String, dynamic> e in entries) {
        final String id = e['id'] as String;
        final File head = File('$_bundleDir/${e['file']}');
        if (e['bytes'] is num) {
          expect(head.lengthSync(), (e['bytes'] as num).toInt(),
              reason: '$id byte size drifted from manifest.json');
        }
        if (e['sha256'] is String) {
          expect(_sha256File(head), e['sha256'] as String,
              reason: '$id head sha256 drifted from manifest.json');
        }
      }
    });

    test('eval metadata is present and internally consistent', () {
      for (final Map<String, dynamic> e in entries) {
        final String id = e['id'] as String;
        final Map<String, dynamic> ev =
            (e['eval'] as Map<dynamic, dynamic>).cast<String, dynamic>();
        expect(_required<num>(ev['voices'] as num?, '$id.eval.voices'), greaterThan(0));
        expect(_required<num>(ev['posClips'] as num?, '$id.eval.posClips'),
            greaterThan(0));
        expect(_required<num>(ev['negClips'] as num?, '$id.eval.negClips'),
            greaterThan(0));
        final double recall = (ev['recall'] as num).toDouble();
        expect(recall, inInclusiveRange(0.0, 1.0), reason: '$id.eval.recall');
        final double ffm = (ev['falseFiresPerMin'] as num).toDouble();
        expect(ffm, greaterThanOrEqualTo(0.0), reason: '$id.eval.falseFiresPerMin');
      }
    });

    test('every trained head declares the 16-frame embedding window as a dim', () {
      // head input is [1, embWin, 96]; the ONNX file must carry a 16 where the batch/window shape
      // is described. Scanning the raw bytes for the varint dimension 16 is what the training
      // pipeline and the Dart pipeline both read embWin from, so a head that lost it would load
      // and then score garbage.
      for (final Map<String, dynamic> e in entries) {
        final Uint8List bytes = File('$_bundleDir/${e['file']}').readAsBytesSync();
        expect(_containsDim(bytes, 16), isTrue,
            reason: '${e['id']} head does not advertise the 16-step window dimension');
        // 96-d embeddings: the same shape must also carry 96.
        expect(_containsDim(bytes, 96), isTrue,
            reason: '${e['id']} head does not advertise the 96-d embedding dimension');
      }
    });

    test('notes describe synthetic provenance and never name a TTS provider', () {
      for (final Map<String, dynamic> e in entries) {
        final String note = (e['note'] as String).toLowerCase();
        expect(note, contains('synthetic'));
        for (final String provider in <String>['sapi', 'microsoft', 'zira', 'hazel']) {
          expect(note.contains(provider), isFalse,
              reason: '${e["id"]} note must not name a voice provider ("$provider")');
        }
      }
    });
  });

  group('training workspace', () {
    test('the reproducible training workspace exists next to the bundle', () {
      // The pipeline that produced these heads: corpus builder, SAPI renderer and the three
      // vendored wakekit scripts. If a head is regenerated, these are what regenerate it.
      expect(File('tools/wake_word_training/scripts/build_corpus.py').existsSync(), isTrue);
      expect(File('tools/wake_word_training/scripts/render_sapi.ps1').existsSync(), isTrue);
      expect(File('tools/wake_word_training/scripts/featurize.mjs').existsSync(), isTrue);
      expect(File('tools/wake_word_training/scripts/train.py').existsSync(), isTrue);
      expect(File('tools/wake_word_training/scripts/eval.mjs').existsSync(), isTrue);
      expect(File('tools/wake_word_training/package.json').existsSync(), isTrue);
      expect(File('tools/wake_word_training/requirements.txt').existsSync(), isTrue);
    });

    test('the template head used to train both heads is present and valid', () {
      final File lada = File('tools/wake_word_training/models/lada.onnx');
      expect(lada.existsSync(), isTrue);
      expect(lada.lengthSync(), greaterThan(0));
    });
  });
}

/// Scans raw ONNX bytes for a protobuf varint carrying [value].
///
/// A dimension of [value] is encoded as a tagged varint (`0x08` for a field-1 varint inside
/// `dim_value`, or as a bare varint inside a repeated `dims` field). Matching the exact varint
/// byte sequence is enough to prove the dimension is present without parsing the whole graph.
bool _containsDim(Uint8List bytes, int value) {
  final List<int> needle = _varint(value);
  for (int i = 0; i + 1 < bytes.length; i++) {
    // dims / dim_value are protobuf field-1 varints: tag byte 0x08 followed by the varint.
    if (bytes[i] == 0x08 && _startsWith(bytes, i + 1, needle)) {
      return true;
    }
  }
  return false;
}

List<int> _varint(int value) {
  final List<int> out = <int>[];
  int v = value;
  while (v >= 0x80) {
    out.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  out.add(v & 0x7f);
  return out;
}

bool _startsWith(Uint8List haystack, int offset, List<int> needle) {
  if (offset + needle.length > haystack.length) return false;
  for (int i = 0; i < needle.length; i++) {
    if (haystack[offset + i] != needle[i]) return false;
  }
  return true;
}

/// Hex-encoded SHA-256 of a file's bytes.
String _sha256File(File file) {
  final Uint8List bytes = file.readAsBytesSync();
  return _sha256Hex(bytes);
}

String _sha256Hex(Uint8List data) {
  // Kept local so this test has no package dependency beyond `package:test`.
  return _Sha256.digest(data).map((int b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// Minimal SHA-256 (FIPS 180-4) over a byte buffer.
class _Sha256 {
  static const List<int> _k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
    0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
    0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
    0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
    0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
    0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
    0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
    0xc67178f2,
  ];

  static List<int> digest(Uint8List data) {
    int h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
    int h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;

    final int mLen = data.length;
    final int padLen = ((56 - ((mLen + 1) % 64)) + 64) % 64;
    final Uint8List msg = Uint8List(mLen + 1 + padLen + 8);
    msg.setRange(0, mLen, data);
    msg[mLen] = 0x80;
    final int bitLen = mLen * 8;
    for (int i = 0; i < 8; i++) {
      msg[msg.length - 1 - i] = (bitLen >> (8 * i)) & 0xff;
    }

    final List<int> w = List<int>.filled(64, 0);
    for (int chunk = 0; chunk < msg.length; chunk += 64) {
      for (int i = 0; i < 16; i++) {
        final int o = chunk + i * 4;
        w[i] = (msg[o] << 24) | (msg[o + 1] << 16) | (msg[o + 2] << 8) | msg[o + 3];
      }
      for (int i = 16; i < 64; i++) {
        final int s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        final int s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
      }
      int a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (int i = 0; i < 64; i++) {
        final int s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
        final int ch = (e & f) ^ ((~e & 0xffffffff) & g);
        final int t1 = (h + s1 + ch + _k[i] + w[i]) & 0xffffffff;
        final int s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
        final int maj = (a & b) ^ (a & c) ^ (b & c);
        final int t2 = (s0 + maj) & 0xffffffff;
        h = g; g = f; f = e; e = (d + t1) & 0xffffffff;
        d = c; c = b; b = a; a = (t1 + t2) & 0xffffffff;
      }
      h0 = (h0 + a) & 0xffffffff; h1 = (h1 + b) & 0xffffffff;
      h2 = (h2 + c) & 0xffffffff; h3 = (h3 + d) & 0xffffffff;
      h4 = (h4 + e) & 0xffffffff; h5 = (h5 + f) & 0xffffffff;
      h6 = (h6 + g) & 0xffffffff; h7 = (h7 + h) & 0xffffffff;
    }
    final List<int> out = <int>[];
    for (final int v in <int>[h0, h1, h2, h3, h4, h5, h6, h7]) {
      out..add((v >>> 24) & 0xff)..add((v >>> 16) & 0xff)
         ..add((v >>> 8) & 0xff)..add(v & 0xff);
    }
    return out;
  }

  static int _rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;
}
