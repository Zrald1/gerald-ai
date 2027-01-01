// INTEGRATION SIMULATION — the library-first loop end to end against the REAL
// dev-tree artifacts written by the production python paths:
//   * tools/gerald_tools/dynamic/macros/sim_open_notepad_type.macro.json
//     (compiled with trigger template + declared variable)
//   * tools/user_generated/sim_greet_user.py + its README index row
// Uses DEFAULT service resolution exactly as the running app does — zero
// injected paths — and asserts the model-facing prompt carries everything the
// LLM needs to supervise reuse. Fixture files are created in setUp and removed
// in tearDown so the test is self-contained and repeatable.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/macro_index_service.dart';
import 'package:gerald_overlay/agent/script_library_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart'
    show buildGeraldSystemPrompt;

void main() {
  final macroFile = File(
    'tools/gerald_tools/dynamic/macros/sim_open_notepad_type.macro.json',
  );
  final scriptFile = File('tools/user_generated/sim_greet_user.py');
  final readmeFile = File('tools/user_generated/README.md');
  String? originalReadme;

  setUp(() async {
    await macroFile.create(recursive: true);
    await macroFile.writeAsString(
      '{"version": 1, "name": "sim_open_notepad_type", '
      '"created_at": "2027-01-01T11:19:31Z", "requires_approval": false, '
      '"triggers": ["open notepad and type {{text}}"], '
      '"variables": {"1.text": {"name": "text", "description": "the text to type"}}, '
      '"fragile_steps": [], "preconditions": [], "checkpoints": [], '
      '"steps": [{"i": 0, "seq": 0, "tool": "terminal_launch"}, '
      '{"i": 1, "seq": 1, "tool": "type_text", "args": {"text": "{{var:1.text}}"}, '
      '"redacted_args": ["1.text"]}]}\n',
      flush: true,
    );
    await scriptFile.writeAsString(
      '"""Print a greeting for the named user (sim artifact)."""\n'
      'import sys\n\n'
      'if __name__ == "__main__":\n'
      '    name = sys.argv[1] if len(sys.argv) > 1 else "world"\n'
      '    print(f"hello {name}")\n',
      flush: true,
    );
    originalReadme = await readmeFile.readAsString();
    if (!originalReadme!.contains('sim_greet_user')) {
      const anchor = '| --- | --- | --- | --- |\n';
      await readmeFile.writeAsString(
        originalReadme!.replaceFirst(
          anchor,
          '$anchor| sim_greet_user | 2027-01-01 | Print a greeting for the '
          'named user; argv[1] is the name | no |\n',
        ),
        flush: true,
      );
    }
  });

  tearDown(() async {
    if (macroFile.existsSync()) await macroFile.delete();
    if (scriptFile.existsSync()) await scriptFile.delete();
    if (originalReadme != null) {
      await readmeFile.writeAsString(originalReadme!, flush: true);
    }
  });

  test('both libraries surface into the model-facing prompt', () async {
    final macroSection = await MacroIndexService().promptSection();
    final scriptSection = await ScriptLibraryService().promptSection();

    // The macro index must show the trigger template — the LLM's documentation
    // of what the macro is FOR and what is variable.
    expect(macroSection, contains('sim_open_notepad_type'));
    expect(macroSection, contains('open notepad and type {{text}}'));

    // The script library must surface the README purpose — the LLM's summary
    // for the investigate-first decision.
    expect(scriptSection, contains('sim_greet_user'));
    expect(scriptSection, contains('Print a greeting'));

    final prompt = buildGeraldSystemPrompt(
      macroIndex: macroSection,
      scriptLibrary: scriptSection,
    );
    expect(prompt, contains('<<<MACRO_INDEX'));
    expect(prompt, contains('<<<GENERATED_SCRIPTS'));
    // The discipline must be present in the same prompt the indexes ride in.
    expect(prompt, contains('supervisor of execution'));
    expect(prompt, contains('copy and modify'));
    // ignore: avoid_print
    print('LIBRARY SIM PASS: macro trigger + script purpose in live prompt');
  });
}
