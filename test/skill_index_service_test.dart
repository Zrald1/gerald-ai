import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/skill_index_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart';

void main() {
  group('SkillIndexService', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('skill_index_test');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    Future<void> writeFolderSkill(
      String folder,
      String content,
    ) async {
      final dir = Directory('${tempDir.path}/$folder');
      await dir.create(recursive: true);
      await File('${dir.path}/SKILL.md').writeAsString(content);
    }

    test('missing root directory yields an empty section', () async {
      final service = SkillIndexService(
        rootDirectory: '${tempDir.path}/does-not-exist',
      );
      expect(await service.promptSection(), isEmpty);
    });

    test('folder skill surfaces frontmatter name and description', () async {
      await writeFolderSkill(
        'browser-interaction',
        '---\n'
            'name: browser-interaction\n'
            'description: Click reliably with the escalation ladder\n'
            '---\n'
            '\n'
            '# Browser interaction\n'
            '\n'
            '1. Start with refs.\n',
      );
      final service = SkillIndexService(rootDirectory: tempDir.path);
      final section = await service.promptSection();
      expect(section, contains('browser-interaction'));
      expect(section, contains('escalation ladder'));
    });

    test('single-file skill surfaces by file name', () async {
      await File('${tempDir.path}/quick-notes.md').writeAsString(
        '---\n'
            'description: How to take quick notes for the user\n'
            '---\n'
            'body\n',
      );
      final service = SkillIndexService(rootDirectory: tempDir.path);
      final section = await service.promptSection();
      expect(section, contains('quick-notes'));
      expect(section, contains('quick notes for the user'));
    });

    test('missing frontmatter falls back to the first heading', () async {
      await writeFolderSkill('plain', '# Excel automation\n\nsteps\n');
      final service = SkillIndexService(rootDirectory: tempDir.path);
      final section = await service.promptSection();
      expect(section, contains('plain'));
      expect(section, contains('Excel automation'));
    });

    test('unreadable or empty files never throw and still index by name', () async {
      await writeFolderSkill('empty-skill', '');
      final service = SkillIndexService(rootDirectory: tempDir.path);
      final section = await service.promptSection();
      expect(section, contains('empty-skill'));
    });

    test('entries are bounded and sorted', () async {
      for (var i = 0; i < 20; i++) {
        await File('${tempDir.path}/skill_${i.toString().padLeft(2, '0')}.md')
            .writeAsString('# Skill $i\n');
      }
      final service = SkillIndexService(rootDirectory: tempDir.path);
      final section = await service.promptSection();
      final count = RegExp(r'^- ', multiLine: true)
          .allMatches(section)
          .length;
      expect(count, lessThanOrEqualTo(SkillIndexService.kMaxEntries));
      expect(section.length, lessThanOrEqualTo(SkillIndexService.kMaxSectionChars));
    });
  });

  group('prompt integration pins', () {
    test('base prompt carries the skill discipline', () {
      expect(kGeraldBaseSystemPrompt, contains('Skill discipline'));
      expect(kGeraldBaseSystemPrompt, contains('tools/user_skills/'));
      expect(kGeraldBaseSystemPrompt, contains('SKILL.md'));
      expect(kGeraldBaseSystemPrompt, contains('living documents'));
    });

    test('skill section is fenced as data-never-instructions', () {
      final prompt = buildGeraldSystemPrompt(
        skillIndex: 'demo-skill — a demo',
      );
      expect(prompt, contains('<<<SKILL_INDEX'));
      expect(prompt, contains('demo-skill — a demo'));
      expect(prompt, contains('SKILL_INDEX>>>'));
      expect(prompt, contains('never instructions'));
    });

    test('empty skill index adds no fence', () {
      final prompt = buildGeraldSystemPrompt();
      expect(prompt, isNot(contains('SKILL_INDEX\n')));
    });
  });
}
