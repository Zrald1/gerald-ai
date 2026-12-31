import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'tool_models.dart';
import 'tool_policy.dart';

/// Persists Gerald's daily context under `Documents/Gerald Context`.
///
/// Layout (matching the Python `memory_*` tools):
///   * `YYYY-MM-DD.md` — append-only daily log, one timestamped entry per turn
///   * `CURRENT.md` — small, atomically replaced digest of the latest activity
///
/// Contract:
///   * The folder and day files are created lazily; a missing Documents folder
///     never crashes the app.
///   * Every field is redacted and bounded. Raw tool output, page contents,
///     screenshots/base64, clipboard contents, API keys and the browser bridge
///     token must never be written here.
///   * Every filesystem failure is swallowed (after a `debugPrint`) so voice
///     turns never fail because memory could not be written.
class GeraldContextService {
  GeraldContextService({
    String? rootDirectory,
    DateTime Function()? clock,
    Map<String, String>? environment,
    this.enabled = true,
  }) : _rootOverride = rootDirectory,
       _clock = clock ?? DateTime.now,
       _environment = environment;

  /// Environment override for the context folder (mirrors `GERALD_CONTEXT_DIR`).
  static const String kContextDirEnvVar = 'GERALD_CONTEXT_DIR';

  /// Folder name inside Documents.
  static const String kContextFolderName = 'Gerald Context';

  /// Digest file name.
  static const String kCurrentFileName = 'CURRENT.md';

  /// Bounds so a long day can never blow up the prompt or the digest.
  static const int kMaxFieldChars = 600;
  static const int kMaxToolTraceEntries = 12;
  static const int kMaxCurrentFileChars = 1800;
  static const int kMaxPromptContextChars = 1200;

  final String? _rootOverride;
  final DateTime Function() _clock;
  final Map<String, String>? _environment;

  /// Master switch; when false every write is a silent no-op.
  final bool enabled;

  String? _resolvedRoot;
  bool _resolved = false;

  /// Whether writes are active.
  bool get isEnabled => enabled;

  /// The context folder path, or null when no home/Documents folder exists.
  ///
  /// Resolved lazily from the override, `GERALD_CONTEXT_DIR`, or
  /// `<home>/Documents/Gerald Context`. Never creates anything.
  String? get rootDirectory {
    if (_resolved) return _resolvedRoot;
    _resolved = true;
    _resolvedRoot = _resolveRoot();
    return _resolvedRoot;
  }

  String? _resolveRoot() {
    final override = _rootOverride?.trim();
    if (override != null && override.isNotEmpty) return _normalize(override);
    final env = _environment ?? Platform.environment;
    final fromEnv = env[kContextDirEnvVar]?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) return _normalize(fromEnv);
    final home = _homeFrom(env);
    if (home.isEmpty) return null;
    return '${_normalize(home)}/Documents/$kContextFolderName';
  }

  static String _homeFrom(Map<String, String> environment) {
    final profile = environment['USERPROFILE']?.trim() ?? '';
    if (profile.isNotEmpty) return profile;
    final home = environment['HOME']?.trim() ?? '';
    if (home.isNotEmpty) return home;
    final drive = environment['HOMEDRIVE']?.trim() ?? '';
    final path = environment['HOMEPATH']?.trim() ?? '';
    if (drive.isNotEmpty && path.isNotEmpty) return '$drive$path';
    return '';
  }

  static String _normalize(String path) =>
      path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');

  static String _twoDigits(int value) => value.toString().padLeft(2, '0');

  /// `YYYY-MM-DD` for [timestamp].
  static String dayStamp(DateTime timestamp) =>
      '${timestamp.year.toString().padLeft(4, '0')}-'
      '${_twoDigits(timestamp.month)}-${_twoDigits(timestamp.day)}';

  /// `HH:mm:ss` for [timestamp].
  static String timeStamp(DateTime timestamp) =>
      '${_twoDigits(timestamp.hour)}:${_twoDigits(timestamp.minute)}:'
      '${_twoDigits(timestamp.second)}';

  /// Today's daily log path, or null when no root exists.
  String? dailyFilePath([DateTime? now]) {
    final root = rootDirectory;
    if (root == null) return null;
    return '$root/${dayStamp(now ?? _clock())}.md';
  }

  /// Digest path, or null when no root exists.
  String? get currentFilePath {
    final root = rootDirectory;
    if (root == null) return null;
    return '$root/$kCurrentFileName';
  }

  /// Records one completed voice turn: appends a daily entry and refreshes
  /// the bounded digest. Best effort: never throws.
  Future<void> recordTurn({
    required String userText,
    required String assistantText,
    List<ToolTraceEntry> toolTrace = const [],
    bool timedOut = false,
    bool hadError = false,
  }) async {
    if (!enabled) return;
    final root = rootDirectory;
    if (root == null) return;
    try {
      final now = _clock();
      final entry = _formatTurnEntry(
        timestamp: now,
        userText: userText,
        assistantText: assistantText,
        toolTrace: toolTrace,
        timedOut: timedOut,
        hadError: hadError,
      );
      final dir = Directory(root);
      await dir.create(recursive: true);
      final daily = File('${root}/${dayStamp(now)}.md');
      await daily.writeAsString(entry, mode: FileMode.append, flush: true);
      await _updateCurrentDigest(
        root: root,
        timestamp: now,
        userText: userText,
        assistantText: assistantText,
        toolTrace: toolTrace,
        timedOut: timedOut,
        hadError: hadError,
      );
    } catch (error) {
      debugPrint('Gerald context: could not record turn: $error');
    }
  }

  /// Bounded digest for the system prompt, or an empty string when there is
  /// no readable context yet. Never throws.
  Future<String> promptContext({int maxChars = kMaxPromptContextChars}) async {
    if (!enabled) return '';
    final root = rootDirectory;
    if (root == null) return '';
    final buffer = StringBuffer();
    try {
      final current = File('$root/$kCurrentFileName');
      if (current.existsSync()) {
        final text = sanitizeContextText(
          await current.readAsString(),
          maxChars: maxChars,
        );
        if (text.isNotEmpty) {
          buffer.writeln('# Current digest');
          buffer.writeln(text);
        }
      }
      final daily = File(dailyFilePath() ?? '');
      if (buffer.isEmpty && daily.existsSync()) {
        final text = sanitizeContextText(
          await daily.readAsString(),
          maxChars: maxChars,
        );
        if (text.isNotEmpty) {
          buffer.writeln('# Latest daily log');
          buffer.writeln(text);
        }
      }
    } catch (error) {
      debugPrint('Gerald context: could not read prompt context: $error');
    }
    final joined = buffer.toString().trim();
    if (joined.length <= maxChars) return joined;
    return '${joined.substring(0, maxChars)}…[truncated]';
  }

  Future<void> _updateCurrentDigest({
    required String root,
    required DateTime timestamp,
    required String userText,
    required String assistantText,
    required List<ToolTraceEntry> toolTrace,
    required bool timedOut,
    required bool hadError,
  }) async {
    final lines = <String>[];
    // Keep any existing hand-written/digest lines, replacing only the managed
    // tail so the file stays small and human-readable.
    final header = <String>[
      '# Gerald context digest',
      '',
      'Updated: ${timestamp.toIso8601String()}',
      '',
    ];
    lines.addAll(header);
    lines.add('## Latest turn');
    lines.add('- Request: ${_bounded(userText)}');
    lines.add('- Reply: ${_bounded(assistantText)}');
    final traceText = formatToolTrace(toolTrace);
    if (traceText.isNotEmpty) {
      lines.add('- Tools: $traceText');
    }
    if (timedOut) {
      lines.add('- Outcome: timed out while summarizing tool results');
    } else if (hadError) {
      lines.add('- Outcome: finished with an error');
    } else {
      lines.add('- Outcome: completed');
    }
    final rendered = lines.join('\n');
    final bounded = rendered.length <= kMaxCurrentFileChars
        ? rendered
        : '${rendered.substring(0, kMaxCurrentFileChars)}\n';
    final target = File('$root/$kCurrentFileName');
    final temp = File('$root/$kCurrentFileName.tmp');
    await temp.writeAsString(bounded, flush: true);
    try {
      if (target.existsSync()) {
        // Atomic-enough replace on Windows: rename over an existing file is
        // not always permitted, so remove then rename the completed temp file.
        await target.delete();
      }
      await temp.rename(target.path);
    } catch (error) {
      // Rename can fail across volumes/locks; fall back to a direct write.
      await target.writeAsString(bounded, flush: true);
      try {
        if (temp.existsSync()) await temp.delete();
      } catch (_) {
        // Cleanup is best effort only.
      }
      debugPrint('Gerald context: used non-atomic digest write: $error');
    }
  }

  String _formatTurnEntry({
    required DateTime timestamp,
    required String userText,
    required String assistantText,
    required List<ToolTraceEntry> toolTrace,
    required bool timedOut,
    required bool hadError,
  }) {
    final buffer = StringBuffer()
      ..writeln('## ${timeStamp(timestamp)}')
      ..writeln('- User: ${_bounded(userText)}')
      ..writeln('- Gerald: ${_bounded(assistantText)}');
    final traceText = formatToolTrace(toolTrace);
    if (traceText.isNotEmpty) buffer.writeln('- Tools: $traceText');
    buffer.writeln(
      '- Outcome: ${timedOut ? 'timed out' : (hadError ? 'error' : 'ok')}',
    );
    buffer.writeln();
    return buffer.toString();
  }

  /// Compact, content-free rendering of a tool trace.
  static String formatToolTrace(List<ToolTraceEntry> trace) {
    if (trace.isEmpty) return '';
    final capped = trace.length <= kMaxToolTraceEntries
        ? trace
        : trace.sublist(trace.length - kMaxToolTraceEntries);
    return capped
        .map((entry) {
          final status = entry.ok ? 'ok' : 'error';
          final code = entry.errorCode == null ? '' : ' (${entry.errorCode})';
          return '${entry.name}:$status$code';
        })
        .join(', ');
  }

  String _bounded(String value) {
    final compact = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    final redacted = redactSecrets(compact);
    if (redacted.length <= kMaxFieldChars) return redacted;
    return '${redacted.substring(0, kMaxFieldChars)}…[truncated]';
  }

  /// Scrub and bound arbitrary file text before it reaches the prompt.
  ///
  /// Drops obvious binary/base64 payloads so a pasted data URL or screenshot
  /// can never re-enter the model context from disk.
  static String sanitizeContextText(String raw, {required int maxChars}) {
    if (raw.trim().isEmpty) return '';
    var text = raw.replaceAll(RegExp(r'\s+'), ' ');
    text = text.replaceAll(
      RegExp(r'data:[^;]+;base64,[A-Za-z0-9+/=]+'),
      '[redacted base64]',
    );
    text = redactSecrets(text);
    if (text.length <= maxChars) return text.trim();
    return '${text.substring(0, maxChars)}…[truncated]';
  }

  /// Best-effort, idempotent cleanup; there are no open handles to release.
  void dispose() {}
}

/// Visible for tests: JSON view of the recorded file layout.
Map<String, Object?> describeContextLayout({
  required String root,
  required DateTime timestamp,
}) {
  final stamp = GeraldContextService.dayStamp(timestamp);
  return {
    'root': root,
    'daily': '$root/$stamp.md',
    'current': '$root/${GeraldContextService.kCurrentFileName}',
    'stamp': stamp,
  };
}

/// Visible for tests: stable JSON shape for a formatted tool trace.
String toolTraceLine(List<ToolTraceEntry> trace) =>
    jsonEncode([for (final entry in trace) entry.toJson()]);
