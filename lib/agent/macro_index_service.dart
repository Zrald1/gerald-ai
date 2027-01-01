import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Builds the bounded MACRO_INDEX prompt section from the compiled macros on
/// disk (`tools/gerald_tools/dynamic/macros/*.macro.json`).
///
/// The agent cannot prefer replaying a macro it cannot see: this service is
/// the read-only mirror of the Python `macros.py` storage contract so every
/// brain (classic and realtime) knows what is instantly replayable.
///
/// Contract:
///   * Read-only and fail-closed: a missing directory, unreadable file or
///     malformed JSON yields nothing (never throws into a voice turn).
///   * Bounded: at most [kMaxEntries] entries, newest first; names and the
///     whole section are length-capped so a large macro library can never
///     blow up the prompt.
///   * The directory mirrors `macros.py`: `GERALD_MACRO_DIR` env override
///     wins, then the release layout (`<exe>/data/tools/gerald_tools/
///     dynamic/macros`), then a dev checkout found by walking upwards.
class MacroIndexService {
  MacroIndexService({
    String? rootDirectory,
    Map<String, String>? environment,
    String? executablePath,
  }) : _rootOverride = rootDirectory,
       _environment = environment,
       _executablePath = executablePath;

  /// Matches `ENV_MACRO_DIR` in tools/gerald_tools/macros.py.
  static const String kMacroDirEnvVar = 'GERALD_MACRO_DIR';

  /// Upper bound so a large library can never flood the prompt.
  static const int kMaxEntries = 20;
  static const int kMaxNameChars = 60;
  static const int kMaxSectionChars = 1600;

  final String? _rootOverride;
  final Map<String, String>? _environment;
  final String? _executablePath;

  String? _resolvedRoot;
  bool _resolved = false;

  /// The resolved macros directory, or null when none exists.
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
    final envDir = (env[kMacroDirEnvVar] ?? '').trim();
    if (envDir.isNotEmpty && Directory(envDir).existsSync()) return envDir;
    for (final candidate in _candidates()) {
      if (Directory(candidate).existsSync()) return candidate;
    }
    return null;
  }

  List<String> _candidates() {
    const suffix = 'tools/gerald_tools/dynamic/macros';
    final candidates = <String>[];
    // Release layout: <exe dir>/data/tools/gerald_tools/dynamic/macros.
    final exePath = _executablePath ?? Platform.resolvedExecutable;
    final exeDir = File(exePath).parent.path;
    candidates.add('$exeDir/data/$suffix');
    // Dev layout: walk upwards from the cwd looking for a checkout root.
    var dir = Directory.current;
    for (var i = 0; i < 6; i++) {
      candidates.add('${dir.path}/$suffix');
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return candidates;
  }

  /// Renders the prompt section body (without the fence), or an empty string
  /// when no usable macros exist. Never throws.
  Future<String> promptSection() async {
    try {
      final root = rootDirectory;
      if (root == null) return '';
      final entries = await _readEntries(root);
      if (entries.isEmpty) return '';
      final buffer = StringBuffer();
      for (final entry in entries) {
        final trigger = entry.firstTrigger.isEmpty
            ? ''
            : ' — e.g. "${entry.firstTrigger}"';
        final line = '- ${entry.name} (${entry.stepCount} steps'
            '${entry.requiresApproval ? ', approval required' : ''}'
            '$trigger)\n';
        if (buffer.length + line.length > kMaxSectionChars) break;
        buffer.write(line);
      }
      return buffer.toString().trimRight();
    } catch (error) {
      debugPrint('MacroIndexService: section unavailable: $error');
      return '';
    }
  }

  Future<List<_MacroEntry>> _readEntries(String root) async {
    final dir = Directory(root);
    final files = <File>[];
    await for (final entity in dir.list(recursive: false)) {
      if (entity is File && entity.path.endsWith('.macro.json')) {
        files.add(entity);
      }
    }
    final entries = <_MacroEntry>[];
    for (final file in files) {
      try {
        final raw = await file.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) continue;
        final name = (decoded['name'] as String? ?? '').trim();
        final steps = decoded['steps'];
        if (name.isEmpty || steps is! List) continue;
        var firstTrigger = '';
        final triggers = decoded['triggers'];
        if (triggers is List) {
          for (final trigger in triggers) {
            if (trigger is String && trigger.trim().isNotEmpty) {
              firstTrigger = trigger.trim();
              if (firstTrigger.length > 90) {
                firstTrigger = firstTrigger.substring(0, 90);
              }
              break;
            }
          }
        }
        entries.add(
          _MacroEntry(
            name: name.length > kMaxNameChars
                ? name.substring(0, kMaxNameChars)
                : name,
            stepCount: steps.length,
            requiresApproval: decoded['requires_approval'] == true,
            createdAt: decoded['created_at'] as String? ?? '',
            firstTrigger: firstTrigger,
          ),
        );
      } catch (_) {
        // Malformed or unreadable macro: skip it, never fail the turn.
        continue;
      }
    }
    entries.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    if (entries.length > kMaxEntries) return entries.sublist(0, kMaxEntries);
    return entries;
  }
}

class _MacroEntry {
  const _MacroEntry({
    required this.name,
    required this.stepCount,
    required this.requiresApproval,
    required this.createdAt,
    this.firstTrigger = '',
  });
  final String name;
  final int stepCount;
  final bool requiresApproval;
  final String createdAt;
  final String firstTrigger;
}
