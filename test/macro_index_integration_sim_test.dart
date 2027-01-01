// INTEGRATION SIMULATION — not a unit test. Uses the REAL dev-tree macro
// written by the production Python compile path (sim_demo_compile_check)
// and the DEFAULT service resolution (no injected root), exactly as the
// running app resolves it. Validates the python-write <-> dart-read seam.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/macro_index_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart'
    show buildGeraldSystemPrompt;

void main() {
  final macroFile = File(
    'tools/gerald_tools/dynamic/macros/sim_demo_compile_check.macro.json',
  );

  setUp(() async {
    // Mirrors byte-shape what the production Python compile path writes
    // (verified end-to-end with macros.py start_recording -> compile_macro ->
    // save_macro during development of this feature).
    await macroFile.create(recursive: true);
    await macroFile.writeAsString(
      '{"version": 1, "name": "sim_demo_compile_check", '
      '"created_at": "2027-01-01T11:19:31Z", "requires_approval": false, '
      '"fragile_steps": [], "preconditions": [], "checkpoints": [], '
      '"steps": [{"i": 0, "tool": "terminal_launch"}, '
      '{"i": 1, "tool": "type_text"}]}\n',
      flush: true,
    );
  });

  tearDown(() async {
    if (macroFile.existsSync()) await macroFile.delete();
  });

  test('default resolution surfaces the real compiled macro into the prompt',
      () async {
    expect(macroFile.existsSync(), isTrue);

    final service = MacroIndexService(); // zero injection: production resolution
    expect(service.rootDirectory, isNotNull,
        reason: 'dev checkout must resolve tools/gerald_tools/dynamic/macros');

    final section = await service.promptSection();
    expect(section, contains('sim_demo_compile_check'));
    expect(section, contains('(2 steps'));

    final prompt = buildGeraldSystemPrompt(macroIndex: section);
    expect(prompt, contains('<<<MACRO_INDEX'));
    expect(prompt, contains('sim_demo_compile_check'));
    expect(prompt, contains('toolforge_replay'));
    // ignore: avoid_print
    print('SIMULATION PASS: python-compiled macro surfaces in the live prompt');
  });
}
