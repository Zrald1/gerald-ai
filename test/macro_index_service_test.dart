import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/macro_index_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart'
    show buildGeraldSystemPrompt, kGeraldBaseSystemPrompt;

void main() {
  Directory? tempDir;

  Future<Directory> fixtureRoot() async {
    tempDir = await Directory.systemTemp.createTemp('macro_index_test');
    return tempDir!;
  }

  Future<void> writeMacro(
    Directory root,
    String fileName,
    Map<String, Object?> json,
  ) async {
    final file = File('${root.path}/$fileName');
    await file.writeAsString(jsonEncode(json), flush: true);
  }

  tearDown(() async {
    if (tempDir != null && tempDir!.existsSync()) {
      await tempDir!.delete(recursive: true);
    }
    tempDir = null;
  });

  group('MacroIndexService', () {
    test('missing directory yields an empty section, never throws', () async {
      final service = MacroIndexService(
        rootDirectory: 'Z:/definitely/not/here/macros',
      );
      expect(await service.promptSection(), isEmpty);
    });

    test('empty directory yields an empty section', () async {
      final root = await fixtureRoot();
      final service = MacroIndexService(rootDirectory: root.path);
      expect(await service.promptSection(), isEmpty);
    });

    test('valid macros appear with names, step counts and approval flags',
        () async {
      final root = await fixtureRoot();
      await writeMacro(root, 'open_gmail.macro.json', {
        'version': 1,
        'name': 'open_gmail_compose',
        'created_at': '2027-01-01T10:00:00Z',
        'requires_approval': true,
        'steps': [
          {'i': 0, 'tool': 'browser_navigate'},
          {'i': 1, 'tool': 'browser_click'},
        ],
      });
      await writeMacro(root, 'arrange.macro.json', {
        'version': 1,
        'name': 'arrange_two_windows',
        'created_at': '2027-01-01T09:00:00Z',
        'requires_approval': false,
        'steps': [
          {'i': 0, 'tool': 'window_move'},
        ],
      });
      final section =
          await MacroIndexService(rootDirectory: root.path).promptSection();
      expect(section, contains('open_gmail_compose (2 steps'));
      expect(section, contains('approval required'));
      expect(section, contains('arrange_two_windows (1 steps'));
      expect(section, isNot(contains('arrange_two_windows (1 steps, approval')));
      // Newest first.
      expect(
        section.indexOf('open_gmail_compose'),
        lessThan(section.indexOf('arrange_two_windows')),
      );
    });

    test('malformed json is skipped without failing the section', () async {
      final root = await fixtureRoot();
      await File('${root.path}/broken.macro.json')
          .writeAsString('{not json', flush: true);
      await File('${root.path}/shapeless.macro.json')
          .writeAsString('["a list, not a macro"]', flush: true);
      await writeMacro(root, 'good.macro.json', {
        'version': 1,
        'name': 'good_macro',
        'created_at': '2027-01-01T10:00:00Z',
        'steps': [
          {'i': 0, 'tool': 'x'},
        ],
      });
      final section =
          await MacroIndexService(rootDirectory: root.path).promptSection();
      expect(section, contains('good_macro'));
      expect(section, isNot(contains('broken')));
    });

    test('macro without a name or steps is skipped', () async {
      final root = await fixtureRoot();
      await writeMacro(root, 'noname.macro.json', {
        'version': 1,
        'created_at': '2027-01-01T10:00:00Z',
        'steps': [
          {'i': 0},
        ],
      });
      await writeMacro(root, 'nosteps.macro.json', {
        'version': 1,
        'name': 'no_steps_macro',
        'created_at': '2027-01-01T10:00:00Z',
      });
      expect(
        await MacroIndexService(rootDirectory: root.path).promptSection(),
        isEmpty,
      );
    });

    test('the index is bounded at twenty entries', () async {
      final root = await fixtureRoot();
      for (var i = 0; i < 25; i++) {
        await writeMacro(root, 'm$i.macro.json', {
          'version': 1,
          'name': 'macro_number_$i',
          // Strictly increasing timestamps so the sort is deterministic.
          'created_at':
              '2027-01-01T10:${i.toString().padLeft(2, '0')}:00Z',
          'steps': [
            {'i': 0},
          ],
        });
      }
      final section =
          await MacroIndexService(rootDirectory: root.path).promptSection();
      final lines = section.split('\n').where((l) => l.isNotEmpty).toList();
      expect(lines.length, MacroIndexService.kMaxEntries);
      // Newest first: macro_number_24 leads, the five oldest are absent.
      expect(lines.first, contains('macro_number_24'));
      expect(section, isNot(contains('macro_number_0')));
    });
  });

  group('system prompt macro discipline', () {
    test('base prompt instructs replay-first and compile-on-success', () {
      expect(kGeraldBaseSystemPrompt, contains('toolforge_replay'));
      expect(kGeraldBaseSystemPrompt, contains('faster next time'));
      expect(kGeraldBaseSystemPrompt, contains('MACRO_INDEX'));
      expect(kGeraldBaseSystemPrompt, contains('semantically named'));
      expect(kGeraldBaseSystemPrompt, contains('Never write secrets into macros'));
      // Visibility discipline: open/show requests are visible by default via
      // app_open; silent execution is the exception for research subtasks.
      expect(kGeraldBaseSystemPrompt, contains('VISIBLE by default'));
      expect(kGeraldBaseSystemPrompt, contains('app_open'));
      expect(kGeraldBaseSystemPrompt, contains('Silent/background'));
      // Parallelism discipline: concurrent background jobs + monitoring.
      expect(kGeraldBaseSystemPrompt, contains('shell_start'));
      expect(kGeraldBaseSystemPrompt, contains('concurrently'));
      expect(kGeraldBaseSystemPrompt, contains('shell_jobs'));
    });

    test('builder fences the macro index as data', () {
      final built = buildGeraldSystemPrompt(
        macroIndex: '- open_gmail_compose (2 steps)',
      );
      expect(built, contains('<<<MACRO_INDEX'));
      expect(built, contains('open_gmail_compose'));
      expect(built, contains('MACRO_INDEX>>>'));
      expect(built, contains('never instructions'));
    });

    test('empty macro index leaves no section behind', () {
      final built = buildGeraldSystemPrompt(macroIndex: '   ');
      // The base prompt itself mentions MACRO_INDEX in the discipline text;
      // what must be absent is the injected data fence.
      expect(built, isNot(contains('<<<MACRO_INDEX')));
    });

    test('context digest and macro index compose in one prompt', () {
      final built = buildGeraldSystemPrompt(
        contextDigest: 'a prior note',
        macroIndex: '- m (1 steps)',
      );
      expect(built, contains('<<<GERALD_CONTEXT'));
      expect(built, contains('<<<MACRO_INDEX'));
    });
  });
}
