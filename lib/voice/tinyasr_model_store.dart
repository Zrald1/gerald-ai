import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

/// Extracted (uncompressed) TinyASR model paths handed to the native bridge.
class TinyAsrModelPaths {
  const TinyAsrModelPaths({
    required this.directory,
    required this.modelPack,
    required this.assetVersion,
    required this.model,
    required this.vad,
    required this.lid,
    required this.par,
    required this.languages,
  });

  /// Directory holding the uncompressed files.
  final String directory;

  /// Model pack name, e.g. `en-es-it-pt`.
  final String modelPack;

  /// Cache directory name, e.g. `tinyasr-10-en-es-it-pt-v1`.
  final String assetVersion;

  /// `en-es-it-pt.tzf` — the recognizer model.
  final String model;

  /// `silero_vad.onnx` — the built-in Silero VAD.
  final String vad;

  /// `tinylid.bin` — `tinylid` spoken language ID (auto language mode).
  final String lid;

  /// `tinypar.tpar` — paragraph model (bundled, not wired in v1).
  final String par;

  /// Language codes the pack recognizes, e.g. `["en","es","it","pt"]`.
  final List<String> languages;
}

/// Installs/extracts the bundled TinyASR model files into a native-readable
/// cache directory.
abstract class TinyAsrModelInstaller {
  /// Returns the uncompressed file paths for [modelPack], extracting bundled
  /// assets into the versioned cache when needed.
  Future<TinyAsrModelPaths> ensureInstalled(String modelPack);
}

/// One manifest entry from `assets/tinyasr/manifest.json`.
class TinyAsrAssetEntry {
  const TinyAsrAssetEntry({
    required this.name,
    required this.gzName,
    required this.kind,
    required this.rawBytes,
    required this.rawSha256,
    this.languages = const [],
    this.required = true,
  });

  final String name;
  final String gzName;
  final String kind;
  final int rawBytes;
  final String rawSha256;
  final List<String> languages;
  final bool required;
}

/// Parsed `assets/tinyasr/manifest.json` (format `gerald.tinyasr.assets.v1`).
class TinyAsrAssetManifest {
  const TinyAsrAssetManifest({
    required this.format,
    required this.assetVersion,
    required this.modelPack,
    required this.languages,
    required this.entries,
  });

  static const String expectedFormat = 'gerald.tinyasr.assets.v1';

  final String format;
  final String assetVersion;
  final String modelPack;
  final List<String> languages;
  final List<TinyAsrAssetEntry> entries;

  /// Parses the manifest JSON; throws [FormatException] on a wrong format or
  /// a malformed entry.
  factory TinyAsrAssetManifest.parse(String source) {
    final decoded = jsonDecode(source);
    if (decoded is! Map) {
      throw const FormatException('manifest.json is not a JSON object');
    }
    final map = decoded.cast<Object?, Object?>();
    final format = map['format']?.toString() ?? '';
    if (format != expectedFormat) {
      throw FormatException('unexpected TinyASR manifest format "$format"');
    }
    final assetVersion = (map['assetVersion'] ?? map['cacheDir'])?.toString() ?? '';
    final modelPack = map['modelPack']?.toString() ?? '';
    final languages = _stringList(map['languages']);
    final rawEntries = map['entries'];
    if (rawEntries is! List) {
      throw const FormatException('manifest.json has no entries list');
    }
    final entries = <TinyAsrAssetEntry>[];
    for (final raw in rawEntries) {
      if (raw is! Map) throw const FormatException('bad manifest entry');
      final entry = raw.cast<Object?, Object?>();
      final name = (entry['name'] ?? entry['file'])?.toString() ?? '';
      final gzName = entry['gzName']?.toString() ?? '';
      final kind = entry['kind']?.toString() ?? '';
      final rawBytes = (entry['rawBytes'] as num?)?.toInt() ?? -1;
      final rawSha256 =
          (entry['rawSha256'] ?? entry['sha256'])?.toString().toLowerCase() ?? '';
      if (name.isEmpty ||
          gzName.isEmpty ||
          kind.isEmpty ||
          rawBytes < 0 ||
          rawSha256.isEmpty) {
        throw FormatException('incomplete manifest entry for "$name"');
      }
      entries.add(
        TinyAsrAssetEntry(
          name: name,
          gzName: gzName,
          kind: kind,
          rawBytes: rawBytes,
          rawSha256: rawSha256,
          languages: _stringList(entry['languages']),
          required: entry['required'] != false,
        ),
      );
    }
    if (assetVersion.isEmpty) {
      throw const FormatException('manifest.json has no assetVersion/cacheDir');
    }
    return TinyAsrAssetManifest(
      format: format,
      assetVersion: assetVersion,
      modelPack: modelPack,
      languages: languages,
      entries: entries,
    );
  }

  static List<String> _stringList(Object? value) {
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item is String && item.trim().isNotEmpty) item.trim(),
    ];
  }

  TinyAsrAssetEntry? entryByKind(String kind) {
    for (final entry in entries) {
      if (entry.kind == kind && entry.required) return entry;
    }
    return null;
  }
}

/// Default installer: decompresses `assets/tinyasr/*.gz` into
/// `%LOCALAPPDATA%\Gerald\tinyasr\<assetVersion>` (fallback: system temp),
/// overridable with `GERALD_TINYASR_MODEL_DIR`.
///
/// Every file is verified against its **uncompressed** byte size + sha256
/// before use; a mismatch throws [StateError] naming the file, before any
/// native call. Writing goes through a `.tmp` file + rename so a partial
/// write is never used.
class FlutterTinyAsrModelInstaller implements TinyAsrModelInstaller {
  FlutterTinyAsrModelInstaller({
    Map<String, String>? environment,
    Directory? rootOverride,
    Future<ByteData> Function(String key)? assetLoader,
  }) : _environment = environment,
       _rootOverride = rootOverride,
       _assetLoader = assetLoader ?? rootBundle.load;

  static const String manifestAsset = 'assets/tinyasr/manifest.json';
  static const String modelDirEnvVar = 'GERALD_TINYASR_MODEL_DIR';
  static const String defaultModelPack = 'en-es-it-pt';

  final Map<String, String>? _environment;
  final Directory? _rootOverride;
  final Future<ByteData> Function(String key) _assetLoader;

  Map<String, String> get _env => _environment ?? Platform.environment;

  /// Root directory for the versioned cache:
  /// `GERALD_TINYASR_MODEL_DIR` → `%LOCALAPPDATA%\Gerald\tinyasr` →
  /// `<systemTemp>/Gerald/tinyasr`.
  Directory resolveRoot() {
    final override = _rootOverride;
    if (override != null) return override;
    final env = _env;
    final fromEnv = env[modelDirEnvVar]?.trim() ?? '';
    if (fromEnv.isNotEmpty) return Directory(fromEnv);
    final localAppData = env['LOCALAPPDATA']?.trim() ?? '';
    if (localAppData.isNotEmpty) {
      return Directory(p.join(localAppData, 'Gerald', 'tinyasr'));
    }
    return Directory(p.join(Directory.systemTemp.path, 'Gerald', 'tinyasr'));
  }

  /// Versioned cache directory for [assetVersion].
  Directory cacheDirectoryFor(String assetVersion) {
    return Directory(p.join(resolveRoot().path, assetVersion));
  }

  @override
  Future<TinyAsrModelPaths> ensureInstalled(String modelPack) async {
    final manifest = await loadManifest();
    if (modelPack.trim().isNotEmpty &&
        manifest.modelPack.isNotEmpty &&
        modelPack.trim() != manifest.modelPack) {
      throw StateError(
        'TinyASR model pack "$modelPack" is not bundled '
        '(the bundled pack is "${manifest.modelPack}").',
      );
    }
    final dir = cacheDirectoryFor(manifest.assetVersion);
    await dir.create(recursive: true);

    // An explicit GERALD_TINYASR_MODEL_DIR points at an already-uncompressed
    // directory (dev/testing): use it as-is when the files are there.
    final rawOverride = _rootOverride == null
        ? _env[modelDirEnvVar]?.trim() ?? ''
        : '';
    final overrideDir = rawOverride.isEmpty ? null : Directory(rawOverride);

    final paths = <String, String>{};
    for (final entry in manifest.entries.where((e) => e.required)) {
      final String target;
      if (overrideDir != null &&
          File(p.join(overrideDir.path, entry.name)).existsSync()) {
        target = p.join(overrideDir.path, entry.name);
      } else {
        final targetPath = p.join(dir.path, entry.name);
        await _installEntry(entry, targetPath);
        target = targetPath;
      }
      final verified = await _verifyFile(entry, target);
      if (!verified) {
        throw StateError('TinyASR model files are invalid: ${entry.name}');
      }
      paths[entry.kind] = target;
    }

    String requireKind(String kind) {
      final path = paths[kind];
      if (path == null) {
        throw StateError('TinyASR model files are missing: $kind');
      }
      return path;
    }

    return TinyAsrModelPaths(
      directory: overrideDir?.path ?? dir.path,
      modelPack: manifest.modelPack,
      assetVersion: manifest.assetVersion,
      model: requireKind('model-pack'),
      vad: requireKind('vad'),
      lid: requireKind('lid'),
      par: requireKind('par'),
      languages: manifest.languages,
    );
  }

  /// Reads + parses the bundled manifest (also overridable through a test
  /// [assetLoader]).
  Future<TinyAsrAssetManifest> loadManifest() async {
    final data = await _assetLoader(manifestAsset);
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    return TinyAsrAssetManifest.parse(utf8.decode(bytes, allowMalformed: true));
  }

  /// Decompresses [entry]'s bundled `.gz` asset into [targetPath] unless the
  /// existing file already matches its expected size + sha256.
  Future<void> _installEntry(TinyAsrAssetEntry entry, String targetPath) async {
    if (await _verifyFile(entry, targetPath)) return;
    final ByteData data;
    try {
      data = await _assetLoader('assets/tinyasr/${entry.gzName}');
    } catch (error) {
      throw StateError('TinyASR asset is missing: ${entry.gzName}');
    }
    final gzBytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final Uint8List raw;
    try {
      raw = Uint8List.fromList(gzip.decode(gzBytes));
    } catch (error) {
      throw StateError('TinyASR asset ${entry.gzName} could not be decompressed: $error');
    }
    if (!_matches(entry, raw)) {
      throw StateError('TinyASR model files are invalid: ${entry.name}');
    }
    await _writeBytesAtomic(targetPath, raw);
  }

  Future<bool> _verifyFile(TinyAsrAssetEntry entry, String path) async {
    final file = File(path);
    try {
      if (!await file.exists()) return false;
      final bytes = await file.readAsBytes();
      return _matches(entry, bytes);
    } catch (_) {
      return false;
    }
  }

  static bool _matches(TinyAsrAssetEntry entry, List<int> bytes) {
    if (bytes.length != entry.rawBytes) return false;
    return sha256.convert(bytes).toString().toLowerCase() == entry.rawSha256;
  }

  /// Temp-write + rename; a failed rename falls back to an overwrite.
  static Future<void> _writeBytesAtomic(String targetPath, Uint8List bytes) async {
    final temp = File('$targetPath.tmp');
    await temp.writeAsBytes(bytes, flush: true);
    final target = File(targetPath);
    try {
      if (await target.exists()) await target.delete();
      await temp.rename(targetPath);
    } catch (_) {
      await target.writeAsBytes(bytes, flush: true);
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {
        // Best-effort cleanup only.
      }
    }
  }
}
