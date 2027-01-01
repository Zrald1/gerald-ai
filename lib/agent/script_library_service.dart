import 'dart:io';

import 'package:flutter/foundation.dart';

/// Builds the bounded GENERATED_SCRIPTS prompt section from the agent-written
/// script library (`tools/user_generated/`).
///
/// Purpose: the LLM stays the supervisor of every execution, but it should
/// never rewrite from scratch what a prior turn already wrote and verified.
/// It reads the injected names first, investigates promising scripts with the
/// file tools, then executes them as-is, or copies and modifies them — the
/// write-debug cycle only happens for genuinely new capability.
///
/// Contract:
///   * Read-only and fail-closed: missing folder/README yields empty output;
///     nothing here ever throws into a voice turn.
///   * Primary source is the README index table (`| script | written |
///     purpose | reviewed |`); stray `.py` files missing from the table are
///     still surfaced by name so no work is invisible.
///   * Bounded like the macro index: names and section length are capped.
class ScriptLibraryService {
  ScriptLibraryService({
    String? rootDirectory,
    Map<String, String>? environment,
    String? executablePath,
  }) : _rootOverride = rootDirectory,
       _environment = environment,
       _executablePath = executablePath;

  static const int kMaxEntries = 20;
  static const int kMaxNameChars = 60;
  static const int kMaxPurposeChars = 120;
  static const int kMaxSectionChars = 1600;

  final String? _rootOverride;
  final Map<String, String>? _environment;
  final String? _executablePath;

  String? _resolvedRoot;
  bool _resolved = false;

  /// The resolved user_generated directory, or null when none exists.
  String? get rootDirectory {
    if (_resolved) return _resolvedRoot;
    _resolved = true;
    _resolvedRoot = _resolveRoot();
    return _resolvedRoot;
  }

  String? _resolveRoot() {
    final override = _rootOverride?.trim();
    if (override != null && override.isNotEmpty) {
      return Directory(override).existsSync() ? override : null;
    }
    final env = _environment ?? Platform.environment;
    final envDir = (env['GERALD_USER_GENERATED_DIR'] ?? '').trim();
    if (envDir.isNotEmpty && Directory(envDir).existsSync()) return envDir;
    const suffix = 'tools/user_generated';
    final exePath = _executablePath ?? Platform.resolvedExecutable;
    final exeDir = File(exePath).parent.path;
    final release = '$exeDir/data/$suffix';
    if (Directory(release).existsSync()) return release;
    var dir = Directory.current;
    for (var i = 0; i < 6; i++) {
      final candidate = '${dir.path}/$suffix';
      if (Directory(candidate).existsSync()) return candidate;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  /// Renders the prompt section body (without the fence), or an empty string
  /// when the library is empty. Never throws.
  Future<String> promptSection() async {
    try {
      final root = rootDirectory;
      if (root == null) return '';
      final entries = await _readEntries(root);
      if (entries.isEmpty) return '';
      final buffer = StringBuffer();
      for (final entry in entries) {
        final purpose = entry.purpose.isEmpty ? '' : ' — ${entry.purpose}';
        final line = '- ${entry.name}$purpose\n';
        if (buffer.length + line.length > kMaxSectionChars) break;
        buffer.write(line);
      }
      return buffer.toString().trimRight();
    } catch (error) {
      debugPrint('ScriptLibraryService: section unavailable: $error');
      return '';
    }
  }

  Future<List<_ScriptEntry>> _readEntries(String root) async {
    final purposes = await _readReadmeTable(root);
    final names = <String>{};
    final dir = Directory(root);
    await for (final entity in dir.list(recursive: false)) {
      if (entity is File && entity.path.endsWith('.py')) {
        final fileName = entity.uri.pathSegments.last;
        names.add(fileName.replaceAll(RegExp(r'\.py$'), ''));
      }
    }
    // README rows may reference scripts whose file was removed; files win,
    // but rows are the richer source so union both.
    names.addAll(purposes.keys);
    final sorted = names.toList()..sort();
    final entries = <_ScriptEntry>[];
    for (final name in sorted) {
      if (entries.length >= kMaxEntries) break;
      final trimmed = name.length > kMaxNameChars
          ? name.substring(0, kMaxNameChars)
          : name;
      var purpose = purposes[name] ?? '';
      if (purpose.length > kMaxPurposeChars) {
        purpose = purpose.substring(0, kMaxPurposeChars);
      }
      entries.add(_ScriptEntry(trimmed, purpose));
    }
    return entries;
  }

  /// Parses `| script | written | purpose | reviewed |` rows from the README.
  Future<Map<String, String>> _readReadmeTable(String root) async {
    final out = <String, String>{};
    final readme = File('$root/README.md');
    if (!readme.existsSync()) return out;
    final text = await readme.readAsString();
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('|') || !trimmed.endsWith('|')) continue;
      final cells = trimmed
          .split('|')
          .map((cell) => cell.trim())
          .where((cell) => cell.isNotEmpty)
          .toList();
      if (cells.length < 3) continue;
      final name = cells.first.replaceAll(RegExp(r'\.py$'), '');
      if (name.toLowerCase() == 'script' || name.contains('---')) continue;
      if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(name)) continue;
      final purpose = cells.length >= 3 ? cells[2] : '';
      if (purpose.isNotEmpty && purpose != '_') out[name] = purpose;
    }
    return out;
  }
}

class _ScriptEntry {
  const _ScriptEntry(this.name, this.purpose);
  final String name;
  final String purpose;
}
