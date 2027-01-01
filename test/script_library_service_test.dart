import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/script_library_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart'
    show buildGeraldSystemPrompt, kGeraldBaseSystemPrompt;

void main() {
  Directory? tempDir;

  Future<Directory> fixtureRoot() async {
    tempDir = await Directory.systemTemp.createTemp('script_lib_test');
    return tempDir!;
  }

  tearDown(() async {
    if (tempDir != null && tempDir!.existsSync()) {
      await tempDir!.delete(recursive: true);
    }
    tempDir = null;
  });

  Future<void> writeReadme(Directory root, String tableRows) async {
    await File('${root.path}/README.md').writeAsString(
      '# user_generated\n\n'
      '| Script | Written | Purpose | Reviewed |\n'
      '| --- | --- | --- | --- |\n'
      '$tableRows',
      flush: true,
    );
  }

  group('ScriptLibraryService', () {
    test('missing directory yields empty section, never throws', () async {
      final service = ScriptLibraryService(
        rootDirectory: 'Z:/definitely/not/here/user_generated',
      );
      expect(await service.promptSection(), isEmpty);
    });

    test('empty library yields empty section', () async {
      final root = await fixtureRoot();
      expect(
        await ScriptLibraryService(rootDirectory: root.path).promptSection(),
        isEmpty,
      );
    });

    test('README table rows surface name and purpose', () async {
      final root = await fixtureRoot();
      await writeReadme(
        root,
        '| resize_images | 2027-01-01 | batch-resize images, argv: src dest max_width | no |\n',
      );
      final section =
          await ScriptLibraryService(rootDirectory: root.path).promptSection();
      expect(section, contains('resize_images'));
      expect(section, contains('batch-resize images'));
    });

    test('stray .py files missing from the table still surface by name',
        () async {
      final root = await fixtureRoot();
      await File('${root.path}/orphan_tool.py')
          .writeAsString('# no index row\n', flush: true);
      final section =
          await ScriptLibraryService(rootDirectory: root.path).promptSection();
      expect(section, contains('orphan_tool'));
    });

    test('table header and separator rows are not treated as scripts',
        () async {
      final root = await fixtureRoot();
      await writeReadme(
        root,
        '| real_tool | 2027-01-01 | does real things | yes |\n',
      );
      final section =
          await ScriptLibraryService(rootDirectory: root.path).promptSection();
      expect(section, contains('real_tool'));
      expect(section, isNot(contains('- Script')));
      expect(section, isNot(contains('---')));
    });

    test('stale rows whose file was deleted still surface (documented union)',
        () async {
      final root = await fixtureRoot();
      await writeReadme(
        root,
        '| gone_tool | 2027-01-01 | file deleted but row remains | no |\n',
      );
      final section =
          await ScriptLibraryService(rootDirectory: root.path).promptSection();
      expect(section, contains('gone_tool'));
    });

    test('the index is bounded', () async {
      final root = await fixtureRoot();
      final rows = StringBuffer();
      for (var i = 0; i < 30; i++) {
        rows.writeln(
          '| tool_${i.toString().padLeft(2, '0')} | 2027-01-01 | purpose $i | no |',
        );
      }
      await writeReadme(root, rows.toString());
      final section =
          await ScriptLibraryService(rootDirectory: root.path).promptSection();
      final lines = section.split('\n').where((l) => l.isNotEmpty).toList();
      expect(lines.length, ScriptLibraryService.kMaxEntries);
    });

    test('unreadable malformed readme never throws', () async {
      final root = await fixtureRoot();
      await File('${root.path}/README.md')
          .writeAsString('|||||||\n|no cells\n', flush: true);
      expect(
        await ScriptLibraryService(rootDirectory: root.path).promptSection(),
        isEmpty,
      );
    });
  });

  group('library-first prompt discipline', () {
    test('base prompt mandates supervision and library-first reuse', () {
      expect(kGeraldBaseSystemPrompt, contains('supervisor of execution'));
      expect(kGeraldBaseSystemPrompt, contains('never rewrite'));
      expect(kGeraldBaseSystemPrompt, contains('copy and modify'));
      expect(kGeraldBaseSystemPrompt, contains('GENERATED_SCRIPTS'));
      expect(kGeraldBaseSystemPrompt, contains('investigate'));
    });

    test('builder fences the script library as data', () {
      final built = buildGeraldSystemPrompt(
        scriptLibrary: '- resize_images — batch resize',
      );
      expect(built, contains('<<<GENERATED_SCRIPTS'));
      expect(built, contains('resize_images'));
      expect(built, contains('GENERATED_SCRIPTS>>>'));
    });

    test('empty script library leaves no section behind', () {
      final built = buildGeraldSystemPrompt(scriptLibrary: '  ');
      expect(built, isNot(contains('<<<GENERATED_SCRIPTS')));
    });

    test('macros, scripts and context compose in one prompt', () {
      final built = buildGeraldSystemPrompt(
        contextDigest: 'a note',
        macroIndex: '- m (1 steps)',
        scriptLibrary: '- s — purpose',
      );
      expect(built, contains('<<<GERALD_CONTEXT'));
      expect(built, contains('<<<MACRO_INDEX'));
      expect(built, contains('<<<GENERATED_SCRIPTS'));
    });
  });
}
