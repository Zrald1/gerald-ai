import 'dart:io';

import 'package:flutter/foundation.dart';

/// Builds the bounded SKILL_INDEX prompt section from the agent-maintained
/// skill library (`tools/user_skills/`).
///
/// Skills are reusable, AI-editable procedure documents: where scripts and
/// macros capture mechanics, a skill captures knowledge — how to approach a
/// kind of task, which tools to combine, which pitfalls to avoid. Two shapes
/// are recognised:
///   * `<name>/SKILL.md` — a rich skill folder (instructions plus any
///     supporting files the skill needs),
///   * `<name>.md` — a single-file skill.
/// A YAML-ish frontmatter block may carry `name:` and `description:`; when
/// absent the first markdown heading or first non-empty line stands in.
///
/// Contract: read-only and fail-closed like the macro/script indexes — a
/// missing folder or malformed file never throws into a voice turn, the
/// section is simply smaller. The model is meant to read the full skill file
/// only when the index entry looks relevant (progressive disclosure), and to
/// edit the file in place when the procedure improves — the index then
/// reflects the edit on the next turn automatically.
class SkillIndexService {
  SkillIndexService({
    String? rootDirectory,
    Map<String, String>? environment,
    String? executablePath,
  }) : _rootOverride = rootDirectory,
       _environment = environment,
       _executablePath = executablePath;

  static const int kMaxEntries = 16;
  static const int kMaxNameChars = 60;
  static const int kMaxDescriptionChars = 140;
  static const int kMaxSectionChars = 1600;

  final String? _rootOverride;
  final Map<String, String>? _environment;
  final String? _executablePath;

  String? _resolvedRoot;
  bool _resolved = false;

  /// The resolved user_skills directory, or null when none exists.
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
    final envDir = (env['GERALD_USER_SKILLS_DIR'] ?? '').trim();
    if (envDir.isNotEmpty && Directory(envDir).existsSync()) return envDir;
    const suffix = 'tools/user_skills';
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
  /// when no skills exist. Never throws.
  Future<String> promptSection() async {
    try {
      final root = rootDirectory;
      if (root == null) return '';
      final entries = await _readEntries(root);
      if (entries.isEmpty) return '';
      final buffer = StringBuffer();
      for (final entry in entries) {
        final description =
            entry.description.isEmpty ? '' : ' — ${entry.description}';
        final line = '- ${entry.name}$description\n';
        if (buffer.length + line.length > kMaxSectionChars) break;
        buffer.write(line);
      }
      return buffer.toString().trimRight();
    } catch (error) {
      debugPrint('SkillIndexService: section unavailable: $error');
      return '';
    }
  }

  Future<List<_SkillEntry>> _readEntries(String root) async {
    final entries = <_SkillEntry>[];
    final dir = Directory(root);
    await for (final entity in dir.list(recursive: false)) {
      if (entries.length >= kMaxEntries) break;
      if (entity is File && entity.path.endsWith('.md')) {
        final fileName = entity.uri.pathSegments.last;
        final fallback = fileName.replaceAll(RegExp(r'\.md$'), '');
        entries.add(await _readSkillFile(entity, fallback));
      } else if (entity is Directory) {
        final skillFile = File('${entity.path}/SKILL.md');
        if (await skillFile.exists()) {
          final folderName = entity.uri.pathSegments
              .where((segment) => segment.isNotEmpty)
              .last;
          entries.add(await _readSkillFile(skillFile, folderName));
        }
      }
    }
    entries.sort((a, b) => a.name.compareTo(b.name));
    return entries;
  }

  Future<_SkillEntry> _readSkillFile(File file, String fallbackName) async {
    var name = fallbackName;
    var description = '';
    try {
      final text = await file.readAsString();
      final lines = text.split('\n');
      var inFrontmatter = false;
      var frontmatterDone = false;
      final body = <String>[];
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (i == 0 && line.trim() == '---') {
          inFrontmatter = true;
          continue;
        }
        if (inFrontmatter && line.trim() == '---') {
          inFrontmatter = false;
          frontmatterDone = true;
          continue;
        }
        if (inFrontmatter) {
          final colon = line.indexOf(':');
          if (colon > 0) {
            final key = line.substring(0, colon).trim().toLowerCase();
            final value = line.substring(colon + 1).trim();
            if (key == 'name' && value.isNotEmpty) name = value;
            if (key == 'description' && value.isNotEmpty) description = value;
          }
          continue;
        }
        body.add(line);
      }
      if (!frontmatterDone) {
        // No (or unterminated) frontmatter: the whole file is body.
        body
          ..clear()
          ..addAll(lines);
      }
      if (description.isEmpty) {
        description = _firstBodyLine(body);
      }
    } catch (_) {
      // Unreadable file: surface by name only, never fail the index.
    }
    if (name.length > kMaxNameChars) name = name.substring(0, kMaxNameChars);
    if (description.length > kMaxDescriptionChars) {
      description = description.substring(0, kMaxDescriptionChars);
    }
    return _SkillEntry(name, description);
  }

  String _firstBodyLine(List<String> body) {
    for (final raw in body) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      return line.startsWith('#') ? line.replaceFirst(RegExp(r'^#+\s*'), '') : line;
    }
    return '';
  }
}

class _SkillEntry {
  const _SkillEntry(this.name, this.description);
  final String name;
  final String description;
}
