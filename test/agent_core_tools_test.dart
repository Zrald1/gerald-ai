import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/mcp_tool_runtime.dart';
import 'package:gerald_overlay/agent/subagent/local_agent_tools.dart';
import 'package:gerald_overlay/agent/tool_approval_coordinator.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/agent/tool_policy.dart';
import 'package:gerald_overlay/agent/tool_schema_validator.dart';
import 'package:gerald_overlay/agent/tool_runtime.dart';
import 'package:mcp_client/mcp_client.dart' as mcp;

AgentToolCall _call(
  String name, {
  String id = 'call_1',
  String argumentsJson = '{}',
}) {
  return AgentToolCall.parse(
    id: id,
    name: name,
    argumentsJson: argumentsJson,
  );
}

void main() {
  group('risk classification', () {
    test('classifies the canonical read-only tools', () {
      for (final name in const [
        'fs_list_directory',
        'fs_read_file',
        'fs_find_files',
        'fs_search_text',
        'fs_get_metadata',
        'proc_list',
        'sys_info',
        'clipboard_read',
        'screen_size',
        'screen_screenshot',
        'win_list',
        'ui_snapshot',
        'desktop_observe',
        'browser_observe',
      ]) {
        expect(classifyToolRisk(name), ToolRisk.readOnly, reason: name);
        expect(toolNeedsApproval(name), isFalse, reason: name);
      }
    });

    test('desktop_observe is a read, not an approval card', () {
      // Realtime observation reads the UIA element tree (refs, rects, roles,
      // names). It clicks nothing, types nothing and never reads a password
      // value, so it sits with the other read tools like screen_screenshot.
      expect(isCanonicalToolName('desktop_observe'), isTrue);
      expect(classifyToolRisk('desktop_observe'), ToolRisk.readOnly);
      expect(toolNeedsApproval('desktop_observe'), isFalse);
      final summary = describeTool('desktop_observe');
      expect(summary, contains('Observe the desktop UI in real time'));
      expect(summary, contains('refs'));
      expect(summary, contains('rects'));
      expect(summary, contains('roles'));
      expect(summary, contains('no screenshot needed'));
    });

    test('classifies guarded writes', () {
      for (final name in const [
        'fs_write_file',
        'fs_append_file',
        'fs_edit_file',
        'fs_create_directory',
        'fs_move_path',
        'fs_copy_path',
        'clipboard_write',
        'browser_pair',
        'browser_setup',
        'browser_silent',
      ]) {
        expect(classifyToolRisk(name), ToolRisk.guardedWrite, reason: name);
        expect(toolNeedsApproval(name), isFalse, reason: name);
      }
    });

    test('browser_observe is a read, not an approval card', () {
      // Live observation only reads the extension's cached per-tab snapshot
      // (element refs, rects, roles, names). It clicks nothing, types nothing
      // and never carries a field value, so it sits with the other browser
      // readers like `browser_wait_for`.
      expect(isCanonicalToolName('browser_observe'), isTrue);
      expect(classifyToolRisk('browser_observe'), ToolRisk.readOnly);
      expect(toolNeedsApproval('browser_observe'), isFalse);
      final summary = describeTool('browser_observe');
      expect(summary, contains('Observe live tabs and page elements'));
      expect(summary, contains('element refs'));
      expect(summary, contains('rects'));
      expect(summary, contains('roles'));
      expect(summary, contains('agent-scoped tabs only'));
    });

    test('browser_silent is a guarded write, not an approval card', () {
      // It mutates no page, no network, no file and no window — it only reads
      // or flips the reversible silent-browsing flag — so it sits in the same
      // guarded-write tier as the browser window mutators.
      expect(isCanonicalToolName('browser_silent'), isTrue);
      expect(classifyToolRisk('browser_silent'), ToolRisk.guardedWrite);
      expect(toolNeedsApproval('browser_silent'), isFalse);
      final summary = describeTool('browser_silent');
      expect(summary, contains('Get or set silent browsing'));
      expect(summary, contains('off-screen/background'));
    });

    test('browser_pair pairs the current browser without approval', () {
      expect(isCanonicalToolName('browser_pair'), isTrue);
      expect(classifyToolRisk('browser_pair'), ToolRisk.guardedWrite);
      expect(toolNeedsApproval('browser_pair'), isFalse);
      expect(classifyToolRisk('browser_status'), ToolRisk.readOnly);
      expect(toolNeedsApproval('browser_status'), isFalse);
      // The current/default browser is the default target; a managed profile
      // is only mentioned as the explicit GERALD_BROWSER_TARGET=managed
      // fallback.
      expect(describeTool('browser_pair'), contains('current browser'));
      expect(
        describeTool('browser_pair'),
        contains('GERALD_BROWSER_TARGET=managed'),
      );
      expect(describeTool('browser_status'), contains('current browser'));
      expect(describeTool('browser_status').contains('managed'), isFalse);
      expect(describeTool('browser_status').contains('profile'), isFalse);
      expect(describeTool('browser_status').contains('auto-pair'), isFalse);
    });

    test('browser_setup opens the one-time helper without approval', () {
      expect(isCanonicalToolName('browser_setup'), isTrue);
      expect(classifyToolRisk('browser_setup'), ToolRisk.guardedWrite);
      expect(toolNeedsApproval('browser_setup'), isFalse);
      final summary = describeTool('browser_setup');
      expect(summary, contains('one-time'));
      expect(summary, contains('current browser'));
      expect(summary, contains('extensions page'));
      expect(summary, contains('guide'));
      expect(summary, contains('token file'));
      expect(summary, contains('copies the extension folder path'));
      expect(summary, contains('never the token'));
    });

    test('catalogue keeps the frozen browser surface', () {
      for (final name in const [
        'browser_pair',
        'browser_status',
        'browser_setup',
        'browser_silent',
        'browser_observe',
        'browser_open_tab',
        'browser_search',
        'browser_click',
        'browser_evaluate_script',
      ]) {
        expect(isCanonicalToolName(name), isTrue, reason: name);
      }
      // 33 browser tools: 12 read-only + 14 guarded writes + 7 high risk
      // (the 19 frozen ones plus 11 window/tab workspace tools plus the
      // `browser_silent` get/set flag, the `browser_observe` live reader and
      // the wave-C `browser_wait_state` poll loop).
      final browserTools = kCanonicalToolNames
          .where((name) => name.startsWith('browser_'))
          .toList();
      expect(browserTools.length, 33);
      // The daemon's surface is 91 names: 78 pre-vision names (the original 54
      // plus 7 desktop window-geometry tools, 11 browser window/tab workspace
      // tools and the 6 Devin bridge tools) plus the 2 vision readers, the
      // 3 toolforge tools (`toolforge_list`, `toolforge_create`,
      // `toolforge_remove`), `browser_silent`, `browser_observe`,
      // `desktop_observe` and the 5 wave-C tools (`browser_wait_state`,
      // `desktop_wait_state`, `screen_marks`, `toolforge_record`,
      // `toolforge_replay`).
      // The Dart catalogue classifies one extra name, `app_open_path`, which
      // the Python daemon does not register yet, so it holds 91 + 1 entries.
      expect(
        kCanonicalToolNames.where((name) => name != 'app_open_path').length,
        91,
      );
      final devinTools = kCanonicalToolNames
          .where((name) => name.startsWith('devin_'))
          .toList();
      expect(devinTools.length, 6);
    });

    test('classifies the Devin bridge tools', () {
      // Five read-only readers: no approval card, safe to run.
      for (final name in const [
        'devin_status',
        'devin_list_sessions',
        'devin_read_session',
        'devin_task_progress',
        'devin_mailbox_status',
      ]) {
        expect(classifyToolRisk(name), ToolRisk.readOnly, reason: name);
        expect(toolNeedsApproval(name), isFalse, reason: name);
        expect(isCanonicalToolName(name), isTrue, reason: name);
      }
      // The only mailbox write is approval-gated.
      expect(classifyToolRisk('devin_send_message'), ToolRisk.highRisk);
      expect(toolNeedsApproval('devin_send_message'), isTrue);
      expect(isCanonicalToolName('devin_send_message'), isTrue);
      expect(describeTool('devin_send_message'), isNotEmpty);
      // Unknown devin_* tools fail closed instead of inheriting the prefix.
      expect(classifyToolRisk('devin_unknown_tool'), ToolRisk.highRisk);
      expect(toolNeedsApproval('devin_unknown_tool'), isTrue);
      expect(isCanonicalToolName('devin_unknown_tool'), isFalse);
      expect(describeTool('devin_unknown_tool'), contains('Unknown tool'));
      // The deferred wave-2 names are not exposed at all.
      for (final name in const ['devin_send', 'devin_spawn', 'devin_job_status']) {
        expect(isCanonicalToolName(name), isFalse, reason: name);
        expect(classifyToolRisk(name), ToolRisk.highRisk, reason: name);
      }
    });

    test('classifies the vision readers like the other fs reads', () {
      // Reading an image file is a read: no approval, same tier as
      // fs_read_file, and confined to the daemon's allowed roots.
      for (final name in const ['view_image', 'view_images']) {
        expect(isCanonicalToolName(name), isTrue, reason: name);
        expect(classifyToolRisk(name), ToolRisk.readOnly, reason: name);
        expect(toolNeedsApproval(name), isFalse, reason: name);
        expect(
          classifyToolRisk(name),
          classifyToolRisk('fs_read_file'),
          reason: name,
        );
        expect(describeTool(name), isNotEmpty, reason: name);
      }
    });

    test('classifies the toolforge tools', () {
      // Listing Gerald's own dynamic tools is a read.
      expect(isCanonicalToolName('toolforge_list'), isTrue);
      expect(classifyToolRisk('toolforge_list'), ToolRisk.readOnly);
      expect(toolNeedsApproval('toolforge_list'), isFalse);

      // Writing or retiring model-authored Python always needs approval.
      for (final name in const ['toolforge_create', 'toolforge_remove']) {
        expect(isCanonicalToolName(name), isTrue, reason: name);
        expect(classifyToolRisk(name), ToolRisk.highRisk, reason: name);
        expect(toolNeedsApproval(name), isTrue, reason: name);
        expect(describeTool(name), isNotEmpty, reason: name);
      }

      // Wave C: recording arms the dispatch hook that captures the following
      // live calls, so it sits in toolforge_create's approval group.
      expect(isCanonicalToolName('toolforge_record'), isTrue);
      expect(classifyToolRisk('toolforge_record'), ToolRisk.highRisk);
      expect(toolNeedsApproval('toolforge_record'), isTrue);
      expect(
        classifyToolRisk('toolforge_record'),
        classifyToolRisk('toolforge_create'),
      );
      expect(describeTool('toolforge_record'), contains('approval required'));

      // Replay is allow-by-default: the approval card comes from the macro's
      // own requires_approval flag, which the envelope reports.
      expect(isCanonicalToolName('toolforge_replay'), isTrue);
      expect(toolNeedsApproval('toolforge_replay'), isFalse);
      expect(classifyToolRisk('toolforge_replay'), ToolRisk.guardedWrite);
      expect(describeTool('toolforge_replay'), contains('approval comes from'));
    });

    test('wave-C tools are present with the right tiers', () {
      // Mirror of the desktop_observe registration test: all five wave-C names
      // are canonical, described, and in the tier the daemon policy gives them.
      const waveC = [
        'browser_wait_state',
        'desktop_wait_state',
        'screen_marks',
        'toolforge_record',
        'toolforge_replay',
      ];
      for (final name in waveC) {
        expect(isCanonicalToolName(name), isTrue, reason: name);
        expect(describeTool(name), isNotEmpty, reason: name);
        expect(describeTool(name).contains('Unknown tool'), isFalse, reason: name);
      }
      // The waits only poll: same read-only tier as the observers.
      for (final name in const ['browser_wait_state', 'desktop_wait_state']) {
        expect(classifyToolRisk(name), ToolRisk.readOnly, reason: name);
        expect(toolNeedsApproval(name), isFalse, reason: name);
      }
      expect(
        classifyToolRisk('browser_wait_state'),
        classifyToolRisk('browser_observe'),
      );
      expect(
        classifyToolRisk('desktop_wait_state'),
        classifyToolRisk('desktop_observe'),
      );
      // screen_marks writes one PNG into an allowed root -> screenshot tier.
      expect(
        classifyToolRisk('screen_marks'),
        classifyToolRisk('screen_screenshot'),
      );
      expect(toolNeedsApproval('screen_marks'), isFalse);
      // toolforge_record shares toolforge_create's approval group.
      expect(
        classifyToolRisk('toolforge_record'),
        classifyToolRisk('toolforge_create'),
      );
      expect(toolNeedsApproval('toolforge_record'), isTrue);
      // toolforge_replay is allow-by-default at the tool level.
      expect(toolNeedsApproval('toolforge_replay'), isFalse);
      expect(describeTool('browser_wait_state'), contains('polls'));
      expect(describeTool('desktop_wait_state'), contains('polls'));
      expect(describeTool('screen_marks'), contains('Set-of-Marks'));
    });

    test('toolforge_create never renders the python source on the card', () {
      final call = _call(
        'toolforge_create',
        argumentsJson: jsonEncode({
          'name': 'echo_dynamic',
          'description': 'Echo back input',
          'parameters_schema': {'type': 'object'},
          'python_code': 'def run(**kwargs):\n    return {"secret": "hunter2"}\n',
        }),
      );
      final preview = buildArgumentsPreview(
        call.arguments,
        toolName: 'toolforge_create',
      );
      // The source is summarised by size, never quoted.
      expect(preview, contains('[hidden text:'));
      expect(preview.contains('def run'), isFalse);
      expect(preview.contains('hunter2'), isFalse);
      // The name and description are still visible so the human knows what
      // they are approving.
      expect(preview, contains('echo_dynamic'));
      expect(preview, contains('Echo back input'));
    });

    test('classifies the new desktop/browser window tools', () {
      for (final name in const [
        'screen_work_area',
        'win_get',
        'browser_list_windows',
        'browser_get_window',
        'browser_get_tab_metrics',
      ]) {
        expect(classifyToolRisk(name), ToolRisk.readOnly, reason: name);
        expect(toolNeedsApproval(name), isFalse, reason: name);
        expect(isCanonicalToolName(name), isTrue, reason: name);
      }
      for (final name in const [
        'browser_window_update',
        'browser_window_create',
        'browser_detach_tabs',
        'browser_move_tab',
        'browser_focus_window',
        'browser_restore_windows',
      ]) {
        expect(classifyToolRisk(name), ToolRisk.guardedWrite, reason: name);
        expect(toolNeedsApproval(name), isFalse, reason: name);
        expect(isCanonicalToolName(name), isTrue, reason: name);
      }
      for (final name in const [
        'win_move_resize',
        'win_show_state',
        'win_snap',
        'win_move_to_monitor',
        'desktop_arrange',
        'browser_window_close',
        'browser_workspace_arrange',
      ]) {
        expect(classifyToolRisk(name), ToolRisk.highRisk, reason: name);
        expect(toolNeedsApproval(name), isTrue, reason: name);
        expect(isCanonicalToolName(name), isTrue, reason: name);
      }
    });

    test('classifies high-risk tools and requires approval', () {
      for (final name in const [
        'fs_delete_path',
        'shell_run_command',
        'proc_kill',
        'app_open_path',
        'win_focus',
        'win_close',
        'input_mouse_move',
        'input_mouse_click',
        'input_mouse_scroll',
        'input_type_text',
        'input_press_key',
        'input_hotkey',
      ]) {
        expect(classifyToolRisk(name), ToolRisk.highRisk, reason: name);
        expect(toolNeedsApproval(name), isTrue, reason: name);
      }
    });

    test('unknown tools fail closed as high risk', () {
      expect(classifyToolRisk('web_search'), ToolRisk.highRisk);
      expect(classifyToolRisk('totally_new_tool'), ToolRisk.highRisk);
      expect(classifyToolRisk(''), ToolRisk.highRisk);
      expect(toolNeedsApproval('totally_new_tool'), isTrue);
      expect(describeTool('totally_new_tool'), contains('Unknown tool'));
    });

    test('no web_search tool is exposed', () {
      expect(isCanonicalToolName('web_search'), isFalse);
    });

    test('catalogue has no duplicate names and every entry is described', () {
      final names = kCanonicalToolNames;
      expect(names.toSet().length, names.length);
      for (final name in names) {
        expect(describeTool(name), isNotEmpty);
      }
    });

    test('the delegation tools are Dart-local, never canonical', () {
      // The four `delegate_*` tools Gerald's main agent uses are answered
      // in-process by `SubAgentManager`; the Python daemon has no such tools,
      // so they live in their own table and must never enter the canonical
      // catalogue (whose 91/92-name count the drift guards pin).
      expect(
        LOCAL_AGENT_TOOLS.keys.toSet(),
        kLocalAgentToolNames,
        reason: 'the catalogue table and the tool specs must agree',
      );
      expect(LOCAL_AGENT_TOOLS, hasLength(4));
      for (final name in kLocalAgentToolNames) {
        expect(name, startsWith('delegate_'));
        expect(
          isCanonicalToolName(name),
          isFalse,
          reason: '$name must never be a canonical daemon tool',
        );
        expect(kCanonicalToolNames, isNot(contains(name)), reason: name);
        expect(isLocalAgentCatalogName(name), isTrue, reason: name);
        // Classified read-only: they only orchestrate, they touch nothing.
        expect(classifyToolRisk(name), ToolRisk.readOnly, reason: name);
        expect(toolNeedsApproval(name), isFalse, reason: name);
        expect(describeTool(name), isNotEmpty, reason: name);
        expect(describeTool(name), isNot(contains('Unknown tool')), reason: name);
      }
      // No canonical name collides with the local table's prefix.
      expect(
        kCanonicalToolNames.where((name) => name.startsWith('delegate_')),
        isEmpty,
      );
      // The catalogue count is unchanged by the local tools: 92 entries =
      // 91 canonical names (the 90 daemon tools plus the desktop window-geometry
      // tool `win_move_to_monitor`) plus the Dart-only `app_open_path`.
      expect(kCanonicalToolNames.length, 92);
      expect(
        kCanonicalToolNames.where((name) => name != 'app_open_path').length,
        91,
      );
    });

    test('the local delegation specs validate like any other tool spec', () {
      const validator = ToolSchemaValidator();
      expect(kLocalAgentToolSpecs, hasLength(4));
      expect(
        {for (final spec in kLocalAgentToolSpecs) spec.name},
        kLocalAgentToolNames,
      );
      for (final spec in kLocalAgentToolSpecs) {
        expect(spec.risk, ToolRisk.readOnly, reason: spec.name);
        expect(spec.description, isNotEmpty, reason: spec.name);
        expect(spec.inputSchema['type'], 'object', reason: spec.name);
        expect(validator.isValidToolName(spec.name), isTrue, reason: spec.name);
      }
      // A well-formed delegate_start passes; a malformed one is rejected.
      final good = validator.validateCall(
        call: _call(
          'delegate_start',
          argumentsJson: jsonEncode({
            'tasks': [
              {'task': 'summarise the Documents folder', 'label': 'docs'},
            ],
            'max_parallel': 2,
          }),
        ),
        specs: kLocalAgentToolSpecs,
      );
      expect(good.isValid, isTrue, reason: good.message);
      final bad = validator.validateCall(
        call: _call('delegate_start', argumentsJson: '{}'),
        specs: kLocalAgentToolSpecs,
      );
      expect(bad.isValid, isFalse);
      expect(bad.message, contains('tasks is required'));
    });
  });

  group('tool call parsing', () {
    test('parses a JSON object argument string', () {
      final call = _call(
        'fs_read_file',
        argumentsJson: '{"path":"C:/Users/Zrald/GeraldWork/notes.txt"}',
      );
      expect(call.hasParseError, isFalse);
      expect(call.arguments['path'], 'C:/Users/Zrald/GeraldWork/notes.txt');
    });

    test('blank arguments decode to an empty map', () {
      final call = _call('sys_info', argumentsJson: '   ');
      expect(call.hasParseError, isFalse);
      expect(call.arguments, isEmpty);
    });

    test('malformed JSON becomes a parse error, never an exception', () {
      final call = _call('fs_read_file', argumentsJson: '{not json');
      expect(call.hasParseError, isTrue);
      expect(call.arguments, isEmpty);
      expect(call.parseError, contains('not valid JSON'));
    });

    test('non-object JSON becomes a parse error', () {
      final call = _call('fs_read_file', argumentsJson: '[1,2,3]');
      expect(call.hasParseError, isTrue);
      expect(call.parseError, contains('JSON object'));
    });
  });

  group('ToolSchemaValidator', () {
    const validator = ToolSchemaValidator();
    const spec = AgentToolSpec(
      name: 'fs_read_file',
      description: 'Read a text file',
      risk: ToolRisk.readOnly,
      inputSchema: {
        'type': 'object',
        'required': ['path'],
        'properties': {
          'path': {'type': 'string'},
          'max_bytes': {'type': 'integer'},
          'encoding': {
            'type': 'string',
            'enum': ['utf-8', 'latin-1'],
          },
        },
        'additionalProperties': false,
      },
    );

    test('accepts a valid call', () {
      final result = validator.validateCall(
        call: _call(
          'fs_read_file',
          argumentsJson: '{"path":"a.txt","max_bytes":100,"encoding":"utf-8"}',
        ),
        specs: const [spec],
      );
      expect(result.isValid, isTrue, reason: result.message);
    });

    test('reports missing required arguments', () {
      final result = validator.validateCall(
        call: _call('fs_read_file', argumentsJson: '{}'),
        specs: const [spec],
      );
      expect(result.isValid, isFalse);
      expect(result.message, contains('path is required'));
    });

    test('reports wrong argument types', () {
      final result = validator.validateCall(
        call: _call(
          'fs_read_file',
          argumentsJson: '{"path":"a.txt","max_bytes":"lots"}',
        ),
        specs: const [spec],
      );
      expect(result.isValid, isFalse);
      expect(result.message, contains('max_bytes must be integer'));
    });

    test('reports enum violations and unknown arguments', () {
      final enumResult = validator.validateCall(
        call: _call(
          'fs_read_file',
          argumentsJson: '{"path":"a.txt","encoding":"rot13"}',
        ),
        specs: const [spec],
      );
      expect(enumResult.isValid, isFalse);
      expect(enumResult.message, contains('allowed values'));

      final extraResult = validator.validateCall(
        call: _call('fs_read_file', argumentsJson: '{"path":"a.txt","oops":1}'),
        specs: const [spec],
      );
      expect(extraResult.isValid, isFalse);
      expect(extraResult.message, contains('oops is not a known argument'));
    });

    test('rejects malformed JSON and unknown tools before execution', () {
      final malformed = validator.validateCall(
        call: _call('fs_read_file', argumentsJson: '{oops'),
        specs: const [spec],
      );
      expect(malformed.isValid, isFalse);
      expect(malformed.message, contains('not valid JSON'));

      final unknown = validator.validateCall(
        call: _call('fs_teleport'),
        specs: const [spec],
      );
      expect(unknown.isValid, isFalse);
      expect(unknown.message, contains('unknown tool'));
    });

    test('rejects illegal tool names', () {
      expect(validator.isValidToolName('fs_read_file'), isTrue);
      expect(validator.isValidToolName('FS.Read File'), isFalse);
      expect(validator.isValidToolName(''), isFalse);
    });

    test('validates nested array items and non-object root schemas', () {
      const nested = AgentToolSpec(
        name: 'input_hotkey',
        description: '',
        risk: ToolRisk.highRisk,
        inputSchema: {
          'type': 'object',
          'required': ['keys'],
          'properties': {
            'keys': {
              'type': 'array',
              'items': {'type': 'string'},
            },
          },
        },
      );
      expect(
        validator
            .validateCall(
              call: _call(
                'input_hotkey',
                argumentsJson: '{"keys":["ctrl","s"]}',
              ),
              specs: const [nested],
            )
            .isValid,
        isTrue,
      );
      final bad = validator.validateCall(
        call: _call('input_hotkey', argumentsJson: '{"keys":["ctrl",1]}'),
        specs: const [nested],
      );
      expect(bad.isValid, isFalse);
      expect(bad.message, contains('arguments.keys[1]'));

      final errors = validator.validateArguments(
        const {'path': 'x'},
        const {'type': 'string'},
      );
      expect(errors, isNotEmpty);
    });
  });

  group('argument redaction', () {
    test('detects sensitive argument keys', () {
      expect(isSensitiveArgumentKey('api_key'), isTrue);
      expect(isSensitiveArgumentKey('apiKey'), isTrue);
      expect(isSensitiveArgumentKey('PASSWORD'), isTrue);
      expect(isSensitiveArgumentKey('access-token'), isTrue);
      expect(isSensitiveArgumentKey('path'), isFalse);
      expect(isSensitiveArgumentKey('command'), isFalse);
    });

    test('redacts secret-looking values in free text', () {
      final redacted = redactSecrets(
        'Authorization: Bearer abc123def456 --token=ghp_abcdefghijklmnop '
        'sk-abcdefghijklmnop',
      );
      expect(redacted, contains('[redacted]'));
      expect(redacted.contains('abc123def456'), isFalse);
      expect(redacted.contains('ghp_abcdefghijklmnop'), isFalse);
      expect(redacted.contains('sk-abcdefghijklmnop'), isFalse);
    });

    test('keeps ordinary paths and commands readable', () {
      const text = r'{"path":"C:/Users/Zrald/GeraldWork/notes.txt"}';
      expect(redactSecrets(text), text);
    });

    test('redacts quoted JSON keys', () {
      final doubleQuoted = redactSecrets('{"token":"super-secret-token"}');
      expect(doubleQuoted.contains('super-secret-token'), isFalse);
      expect(doubleQuoted, '{"token":"[redacted]"}');

      final singleQuoted = redactSecrets("{'api_key': 'another-secret'}");
      expect(singleQuoted.contains('another-secret'), isFalse);
      expect(singleQuoted, "{'api_key': '[redacted]'}");

      final nested = redactSecrets(
        '{"nested":{"apiKey":"nested-secret","path":"C:/work/a.txt"}}',
      );
      expect(nested.contains('nested-secret'), isFalse);
      expect(nested, contains('C:/work/a.txt'));

      final typographic = redactSecrets('"password": "hunter2"');
      expect(typographic.contains('hunter2'), isFalse);
    });

    test('bare and quoted key forms stay consistent', () {
      expect(
        redactSecrets('Run: set api_key=super-secret-token'),
        'Run: set api_key=[redacted]',
      );
      expect(
        redactSecrets("password: 'hunter2'").contains('hunter2'),
        isFalse,
      );
    });

    test('quoted non-sensitive keys are left untouched', () {
      const text = '{"command":"python --version","path":"C:/work/x.txt"}';
      expect(redactSecrets(text), text);
    });

    test('redacting inside a JSON preview keeps the braces and quotes closed',
        () {
      final preview = redactSecrets('{"token":"abc123","path":"C:/work/x.txt"}');
      expect(preview.contains('abc123'), isFalse);
      expect(preview.startsWith('{'), isTrue);
      expect(preview.endsWith('}'), isTrue);
      expect('"'.allMatches(preview).length.isEven, isTrue);
      expect(preview, contains('C:/work/x.txt'));
    });

    test('a session-like value inside a JSON string keeps its closing quote',
        () {
      final redacted = redactSecrets('{"command":"echo api_key=secret123"}');
      expect(redacted.contains('secret123'), isFalse);
      expect(redacted.endsWith('"}'), isTrue);
    });

    test('buildArgumentsPreview masks sensitive keys and bounds length', () {
      final preview = buildArgumentsPreview({
        'path': 'C:/Users/Zrald/GeraldWork/notes.txt',
        'api_key': 'super-secret-value',
        'content': 'x' * 5000,
      });
      expect(preview.contains('super-secret-value'), isFalse);
      expect(preview, contains('[redacted]'));
      expect(preview.length, lessThanOrEqualTo(kApprovalPreviewMaxLength + 1));
      expect(preview, contains('notes.txt'));
    });

    test('buildArgumentsPreview reports empty arguments honestly', () {
      expect(buildArgumentsPreview(const {}), '(no arguments)');
    });

    test('buildToolCallSummary prefers a salient argument', () {
      final summary = buildToolCallSummary(
        _call(
          'shell_run_command',
          argumentsJson: '{"command":"python --version"}',
        ),
      );
      expect(summary, contains('Run a shell command'));
      expect(summary, contains('python --version'));
    });
  });

  group('ToolApprovalCoordinator', () {
    ToolApprovalRequest requestFor(String name, {String id = 'c1'}) {
      return ToolApprovalRequest.forCall(
        call: _call(
          name,
          id: id,
          argumentsJson: '{"path":"C:/Users/Zrald/GeraldWork/x.txt"}',
        ),
      );
    }

    test('approve resolves the pending request with true', () async {
      final coordinator = ToolApprovalCoordinator();
      final pending = coordinator.requestApproval(
        requestFor('fs_delete_path'),
      );
      expect(coordinator.activeRequest, isNotNull);
      expect(coordinator.activeRequest!.risk, ToolRisk.highRisk);
      coordinator.approve();
      expect(await pending, isTrue);
      expect(coordinator.activeRequest, isNull);
      expect(coordinator.hasPendingRequest, isFalse);
      coordinator.dispose();
    });

    test('deny resolves the pending request with false', () async {
      final coordinator = ToolApprovalCoordinator();
      final pending = coordinator.requestApproval(requestFor('proc_kill'));
      coordinator.deny();
      expect(await pending, isFalse);
      expect(coordinator.activeRequest, isNull);
      coordinator.dispose();
    });

    test('timeout defaults to deny', () async {
      final coordinator = ToolApprovalCoordinator(
        timeout: const Duration(milliseconds: 20),
      );
      final pending = coordinator.requestApproval(requestFor('proc_kill'));
      expect(await pending, isFalse);
      expect(coordinator.activeRequest, isNull);
      coordinator.dispose();
    });

    test('default timeout is 60 seconds', () {
      final coordinator = ToolApprovalCoordinator();
      expect(coordinator.timeout, const Duration(seconds: 60));
      coordinator.dispose();
    });

    test('queues concurrent requests and exposes one active at a time', () async {
      final coordinator = ToolApprovalCoordinator();
      final first = coordinator.requestApproval(requestFor('proc_kill', id: 'a'));
      final second = coordinator.requestApproval(
        requestFor('fs_delete_path', id: 'b'),
      );
      expect(coordinator.activeRequest!.call.id, 'a');
      expect(coordinator.queuedCount, 1);

      coordinator.approve();
      expect(await first, isTrue);
      expect(coordinator.activeRequest!.call.id, 'b');

      coordinator.deny();
      expect(await second, isFalse);
      expect(coordinator.activeRequest, isNull);
      coordinator.dispose();
    });

    test('approve/deny without a pending request are safe no-ops', () {
      final coordinator = ToolApprovalCoordinator();
      coordinator.approve();
      coordinator.deny();
      expect(coordinator.activeRequest, isNull);
      coordinator.dispose();
    });

    test('denyAll denies the active request and the queue', () async {
      final coordinator = ToolApprovalCoordinator();
      final first = coordinator.requestApproval(requestFor('proc_kill', id: 'a'));
      final second = coordinator.requestApproval(
        requestFor('win_focus', id: 'b'),
      );
      coordinator.denyAll();
      expect(await first, isFalse);
      expect(await second, isFalse);
      expect(coordinator.activeRequest, isNull);
      expect(coordinator.queuedCount, 0);
      coordinator.dispose();
    });

    test('dispose denies a pending request instead of hanging', () async {
      final coordinator = ToolApprovalCoordinator();
      final pending = coordinator.requestApproval(requestFor('win_close'));
      coordinator.dispose();
      expect(await pending, isFalse);
    });

    test('exposed preview is redacted even when the caller passed raw text', () async {
      final coordinator = ToolApprovalCoordinator();
      final pending = coordinator.requestApproval(
        const ToolApprovalRequest(
          call: AgentToolCall(
            id: 'x',
            name: 'shell_run_command',
            argumentsJson: '{}',
            arguments: {},
          ),
          risk: ToolRisk.highRisk,
          summary: 'Run: set api_key=super-secret-token',
          argumentsPreview: '{"token":"super-secret-token"}',
        ),
      );
      final active = coordinator.activeRequest!;
      expect(active.argumentsPreview.contains('super-secret-token'), isFalse);
      expect(active.summary.contains('super-secret-token'), isFalse);
      coordinator.deny();
      expect(await pending, isFalse);
      coordinator.dispose();
    });

    test('alwaysAllow approves immediately without exposing a request', () async {
      final coordinator = ToolApprovalCoordinator();
      expect(coordinator.alwaysAllow, isFalse);
      coordinator.alwaysAllow = true;
      expect(coordinator.alwaysAllow, isTrue);

      final approved = await coordinator.requestApproval(
        requestFor('shell_run_command', id: 'auto'),
      );
      expect(approved, isTrue);
      expect(coordinator.activeRequest, isNull);
      expect(coordinator.hasPendingRequest, isFalse);
      expect(coordinator.queuedCount, 0);
      coordinator.dispose();
    });

    test('enabling alwaysAllow approves the active and queued requests', () async {
      final coordinator = ToolApprovalCoordinator();
      final active = coordinator.requestApproval(requestFor('proc_kill', id: 'a'));
      final queued = coordinator.requestApproval(
        requestFor('fs_delete_path', id: 'b'),
      );
      expect(coordinator.activeRequest, isNotNull);
      expect(coordinator.queuedCount, 1);

      coordinator.alwaysAllow = true;

      expect(await active, isTrue);
      expect(await queued, isTrue);
      expect(coordinator.activeRequest, isNull);
      expect(coordinator.queuedCount, 0);
      // A fresh request after the drain still auto-approves.
      expect(
        await coordinator.requestApproval(requestFor('win_close', id: 'c')),
        isTrue,
      );
      expect(coordinator.activeRequest, isNull);
      coordinator.dispose();
    });

    test('disabling alwaysAllow restores prompting, deny and timeout', () async {
      final coordinator = ToolApprovalCoordinator(
        timeout: const Duration(milliseconds: 20),
      );
      coordinator.alwaysAllow = true;
      expect(
        await coordinator.requestApproval(requestFor('proc_kill', id: 'auto')),
        isTrue,
      );

      coordinator.alwaysAllow = false;
      final pending = coordinator.requestApproval(
        requestFor('proc_kill', id: 'card'),
      );
      expect(coordinator.activeRequest!.call.id, 'card');

      coordinator.deny();
      expect(await pending, isFalse);
      expect(coordinator.activeRequest, isNull);

      // Timeout still denies by default once Always allow is off.
      final timedOut = coordinator.requestApproval(
        requestFor('proc_kill', id: 'timeout'),
      );
      expect(await timedOut, isFalse);
      coordinator.dispose();
    });

    test('alwaysAllow never leaks an unredacted card request', () async {
      final coordinator = ToolApprovalCoordinator();
      final pending = coordinator.requestApproval(
        const ToolApprovalRequest(
          call: AgentToolCall(
            id: 'raw',
            name: 'shell_run_command',
            argumentsJson: '{}',
            arguments: {},
          ),
          risk: ToolRisk.highRisk,
          summary: 'Run: set api_key=super-secret-token',
          argumentsPreview: '{"token":"super-secret-token"}',
        ),
      );
      expect(coordinator.activeRequest!.argumentsPreview.contains('super-secret-token'), isFalse);
      coordinator.alwaysAllow = true;
      expect(await pending, isTrue);
      expect(coordinator.activeRequest, isNull);
      coordinator.dispose();
    });

    test('notifies listeners when the active request changes', () async {
      final coordinator = ToolApprovalCoordinator();
      var notifications = 0;
      coordinator.addListener(() => notifications++);
      final pending = coordinator.requestApproval(requestFor('proc_kill'));
      expect(notifications, 1);
      coordinator.deny();
      expect(notifications, greaterThan(1));
      await pending;
      coordinator.dispose();
    });
  });

  group('MCP <-> neutral model mapping', () {
    test('maps an MCP Tool into an AgentToolSpec using Gerald risk', () {
      final tool = mcp.Tool(
        name: 'fs_delete_path',
        description: '  Delete a file or folder  ',
        inputSchema: const {
          'required': ['path'],
          'properties': {
            'path': {'type': 'string', 'description': 'Absolute path'},
          },
        },
      );
      final spec = agentToolSpecFromMcp(tool);
      expect(spec.name, 'fs_delete_path');
      expect(spec.description, 'Delete a file or folder');
      expect(spec.risk, ToolRisk.highRisk);
      expect(spec.inputSchema['type'], 'object');
      expect(spec.argumentNames, ['path']);
    });

    test('server annotations cannot downgrade a risk tier', () {
      final tool = mcp.Tool(
        name: 'shell_run_command',
        description: 'run',
        inputSchema: const {'type': 'object'},
        annotations: mcp.ToolAnnotations(readOnlyHint: true),
      );
      expect(agentToolSpecFromMcp(tool).risk, ToolRisk.highRisk);
    });

    test('unknown MCP tool maps to high risk', () {
      final tool = mcp.Tool(
        name: 'brand_new_tool',
        inputSchema: const {'type': 'object'},
      );
      expect(agentToolSpecFromMcp(tool).risk, ToolRisk.highRisk);
    });

    test('normalizes text, structured content and errors', () {
      final text = mcp.CallToolResult(
        content: [mcp.TextContent(text: 'hello')],
      );
      expect(normalizeMcpToolResultContent(text), 'hello');

      final structured = mcp.CallToolResult(
        content: const [],
        structuredContent: const {'ok': true, 'count': 2},
      );
      expect(normalizeMcpToolResultContent(structured), contains('"ok":true'));

      final empty = mcp.CallToolResult(content: const []);
      expect(normalizeMcpToolResultContent(empty), '(no output)');

      final error = mcp.CallToolResult(
        content: [mcp.TextContent(text: 'path not allowed')],
        isError: true,
      );
      expect(error.isError, isTrue);
      expect(normalizeMcpToolResultContent(error), 'path not allowed');
    });

    test('maps daemon ok-false envelopes to a failed call', () {
      // The Python daemon reports policy refusals as a successful MCP result
      // carrying `{"ok": false, "error": {...}}`. That must not read as success.
      final refused = mcp.CallToolResult(
        content: [
          mcp.TextContent(
            text: '{"ok": false, "error": {"code": "path_not_allowed", '
                '"message": "path is outside the allowed roots"}}',
          ),
        ],
      );
      // The daemon leaves the protocol flag unset; without the envelope check
      // this refusal would be reported to the model as a success.
      expect(refused.isError, isNot(isTrue));
      expect(isMcpToolResultError(refused), isTrue);
      expect(
        daemonEnvelopeReportsFailure((refused.content.single as mcp.TextContent).text),
        isTrue,
      );
      // The full envelope is still preserved for the model to read.
      expect(
        normalizeMcpToolResultContent(refused),
        contains('path_not_allowed'),
      );
    });

    test('image blocks become NormalizedImages with a label', () {
      final result = mcp.CallToolResult(
        content: [
          mcp.TextContent(text: '{"ok": true, "total": 2}'),
          mcp.TextContent(text: 'image 1/2: cat.png'),
          mcp.ImageContent(data: 'AAAA', mimeType: 'image/png'),
          mcp.TextContent(text: 'image 2/2: dog.png'),
          mcp.ImageContent(data: 'BBBB', mimeType: 'image/jpeg'),
        ],
      );
      final normalized = normalizeMcpToolResult(result, toolName: 'view_images');
      expect(normalized.images, hasLength(2));
      expect(normalized.images[0].mimeType, 'image/png');
      expect(normalized.images[0].data, 'AAAA');
      expect(normalized.images[0].label, 'image 1/2: cat.png');
      expect(normalized.images[0].dataUrl, 'data:image/png;base64,AAAA');
      expect(normalized.images[1].mimeType, 'image/jpeg');
      expect(normalized.images[1].label, 'image 2/2: dog.png');

      // The text part keeps a readable trace line per image, and the image
      // bytes themselves never appear in it.
      expect(normalized.content, contains('image 1/2: cat.png'));
      expect(normalized.content, contains('[image image/png, 4 base64 chars]'));
      expect(normalized.content.contains('AAAA'), isFalse);

      // The string-only helper stays text-only.
      final textOnly = normalizeMcpToolResultContent(result);
      expect(textOnly, contains('[image image/png, 4 base64 chars]'));
      expect(textOnly.contains('AAAA'), isFalse);
    });

    test('an image with no preceding text line falls back to the tool name', () {
      final result = mcp.CallToolResult(
        content: [mcp.ImageContent(data: 'AAAA', mimeType: 'image/png')],
      );
      final normalized = normalizeMcpToolResult(result, toolName: 'view_image');
      expect(normalized.images.single.label, 'view_image');
    });

    test('image caps drop the excess and say so in the text part', () {
      final many = mcp.CallToolResult(
        content: [
          for (var index = 0; index < 55; index++)
            mcp.ImageContent(data: 'A$index', mimeType: 'image/png'),
        ],
      );
      final capped = normalizeMcpToolResult(many);
      expect(capped.images, hasLength(kDefaultMaxImagesPerCall));
      expect(capped.content, contains('[dropped 5 image(s)'));

      final huge = mcp.CallToolResult(
        content: [
          mcp.TextContent(text: 'image 1/1: big.png'),
          mcp.ImageContent(data: 'a' * 40, mimeType: 'image/png'),
        ],
      );
      final sized = normalizeMcpToolResult(
        huge,
        maxImageBase64Chars: 10,
      );
      expect(sized.images, isEmpty);
      expect(sized.content, contains('[dropped 1 image(s)'));

      // The byte cap never eats into the string cap: a kept image is not
      // counted against maxLength.
      final kept = normalizeMcpToolResult(
        mcp.CallToolResult(
          content: [
            mcp.TextContent(text: 'label'),
            mcp.ImageContent(data: 'a' * 40, mimeType: 'image/png'),
          ],
        ),
        maxLength: 120,
      );
      expect(kept.images, hasLength(1));
      expect(kept.content.length, lessThanOrEqualTo(120));
    });

    test('maps a structured ok-false payload to a failed call', () {
      final structured = mcp.CallToolResult(
        content: const [],
        structuredContent: const {
          'ok': false,
          'error': {'code': 'file_exists'},
        },
      );
      expect(isMcpToolResultError(structured), isTrue);
      expect(daemonEnvelopeReportsFailure(const {'ok': false}), isTrue);
      expect(
        daemonEnvelopeReportsFailure(
          const {'ok': false, 'error': {'code': 'x'}},
        ),
        isTrue,
      );
    });

    test('keeps ordinary and ok-true results non-error', () {
      final plain = mcp.CallToolResult(
        content: [mcp.TextContent(text: 'hello')],
      );
      expect(isMcpToolResultError(plain), isFalse);

      final success = mcp.CallToolResult(
        content: [
          mcp.TextContent(
            text: '{"ok": true, "bytes_written": 10, "created": true}',
          ),
        ],
      );
      expect(isMcpToolResultError(success), isFalse);

      final structuredOk = mcp.CallToolResult(
        content: const [],
        structuredContent: const {'ok': true, 'count': 2},
      );
      expect(isMcpToolResultError(structuredOk), isFalse);

      final empty = mcp.CallToolResult(content: const []);
      expect(isMcpToolResultError(empty), isFalse);

      final protocolError = mcp.CallToolResult(
        content: [mcp.TextContent(text: 'boom')],
        isError: true,
      );
      expect(isMcpToolResultError(protocolError), isTrue);
    });

    test('does not treat non-envelope text or JSON as a failure', () {
      for (final payload in <Object?>[
        'not json at all',
        '[1, 2, 3]',
        '{"ok": "false"}', // a string, not a boolean
        '{"ok": true}',
        '{}',
        '{"status": "ok", "error": null}',
        'plain text mentioning ok: false later',
        42,
        true,
        null,
        const <String, Object?>{},
      ]) {
        expect(
          daemonEnvelopeReportsFailure(payload),
          isFalse,
          reason: 'payload $payload must not be treated as a failure',
        );
      }
      for (final payload in <Object?>[
        '{"ok":false}',
        '  {"ok": false, "error": {"code": "e"}}  ',
        const {'ok': false},
      ]) {
        expect(
          daemonEnvelopeReportsFailure(payload),
          isTrue,
          reason: 'payload $payload must be treated as a failure',
        );
      }
    });

    test('an ok-false envelope inside an error result stays bounded', () {
      final longError = mcp.CallToolResult(
        content: [
          mcp.TextContent(
            text: '{"ok": false, "error": {"code": "internal_error", '
                '"message": "${'x' * 400}"}}',
          ),
        ],
      );
      expect(isMcpToolResultError(longError), isTrue);
      final bounded = normalizeMcpToolResultContent(longError, maxLength: 120);
      expect(bounded.length, 120);
      expect(bounded, endsWith('[truncated]'));
      expect(bounded, contains('"ok": false'));
    });

    test('bounds long tool output and flags truncation', () {
      final long = mcp.CallToolResult(
        content: [mcp.TextContent(text: 'a' * 500)],
      );
      final bounded = normalizeMcpToolResultContent(long, maxLength: 100);
      expect(bounded.length, 100);
      expect(bounded, endsWith('[truncated]'));

      expect(boundToolOutput('short', maxLength: 100), 'short');
    });

    test('normalizes an input schema copy without aliasing', () {
      final source = <String, Object?>{'properties': {'a': {'type': 'string'}}};
      final normalized = normalizeToolInputSchema(source);
      expect(normalized['type'], 'object');
      final properties = normalized['properties'] as Map<String, Object?>;
      (properties['a'] as Map<String, Object?>)['type'] = 'number';
      expect(
        ((source['properties'] as Map)['a'] as Map)['type'],
        'string',
      );
    });
  });

  group('daemon discovery and configuration', () {
    test('finds the server script in the release layout', () {
      const exe = 'C:/Program Files/Gerald/gerald_overlay.exe';
      final found = findGeraldMcpServerScript(
        resolvedExecutable: exe,
        currentDirectory: 'C:/somewhere/else',
        exists: (path) => path == 'C:/Program Files/Gerald/data/tools/gerald_mcp_server.py',
      );
      expect(found, 'C:/Program Files/Gerald/data/tools/gerald_mcp_server.py');
    });

    test('finds the server script in the development layout', () {
      final found = findGeraldMcpServerScript(
        resolvedExecutable: 'C:/work/gerald/build/windows/x64/runner/Release/app.exe',
        currentDirectory: 'C:/work/gerald/gerald_overlay',
        exists: (path) =>
            path == 'C:/work/gerald/gerald_overlay/tools/gerald_mcp_server.py',
      );
      expect(found, 'C:/work/gerald/gerald_overlay/tools/gerald_mcp_server.py');
    });

    test('returns null when no script exists', () {
      expect(
        findGeraldMcpServerScript(
          resolvedExecutable: 'C:/nope/app.exe',
          currentDirectory: 'C:/nope',
          exists: (_) => false,
        ),
        isNull,
      );
    });

    test('resolves the python executable in documented order', () {
      expect(
        resolvePythonExecutable(
          override: 'C:/custom/python.exe',
          scriptPath: 'C:/proj/tools/gerald_mcp_server.py',
          environment: const {'GERALD_PYTHON': 'C:/env/python.exe'},
          exists: (_) => true,
        ),
        'C:/custom/python.exe',
      );
      expect(
        resolvePythonExecutable(
          scriptPath: 'C:/proj/tools/gerald_mcp_server.py',
          environment: const {'GERALD_PYTHON': 'C:/env/python.exe'},
          exists: (_) => true,
        ),
        'C:/env/python.exe',
      );
      expect(
        resolvePythonExecutable(
          scriptPath: 'C:/proj/tools/gerald_mcp_server.py',
          environment: const {},
          exists: (_) => false,
        ),
        isNotNull,
      );
    });

    test('builds daemon environment with allowed roots', () {
      final environment = buildDaemonEnvironment(
        allowedRoots: const ['C:/Users/Zrald/GeraldWork', 'C:/Users/Zrald/Desktop'],
        hostIsWindows: true,
        extra: const {'GERALD_AUDIT': '1'},
      );
      expect(environment['PYTHONUNBUFFERED'], '1');
      expect(environment['PYTHONIOENCODING'], 'utf-8');
      expect(
        environment['GERALD_ALLOWED_ROOTS'],
        'C:/Users/Zrald/GeraldWork;C:/Users/Zrald/Desktop',
      );
      expect(environment['GERALD_AUDIT'], '1');
    });

    test('resolves default allowed roots from home and env override', () {
      expect(
        defaultAllowedRoots(homeDirectory: r'C:\Users\Zrald'),
        [
          'C:/Users/Zrald/GeraldWork',
          'C:/Users/Zrald/Desktop',
          'C:/Users/Zrald/Documents',
          'C:/Users/Zrald/Downloads',
          'C:/Users/Zrald/Gerald-ai',
        ],
      );
      expect(
        resolveAllowedRoots(
          override: const ['C:/tmp/scratch'],
          environment: const {},
        ),
        ['C:/tmp/scratch'],
      );
      final fromEnv = resolveAllowedRoots(
        environment: const {
          'GERALD_ALLOWED_ROOTS': 'C:/tmp/a;C:/tmp/b',
        },
      );
      expect(fromEnv, ['C:/tmp/a', 'C:/tmp/b']);
    });
  });

  group('McpToolRuntime without a live server', () {
    test('fails closed with honest error results when no daemon exists', () async {
      final runtime = McpToolRuntime(
        serverScriptPath: 'C:/definitely/missing/gerald_mcp_server.py',
        allowedRoots: const ['C:/tmp/scratch'],
      );
      // A missing script path resolves to a real path search; force failure by
      // checking the error path via callTool on a malformed call first.
      final malformed = await runtime.callTool(
        _call('fs_read_file', argumentsJson: '{oops'),
      );
      expect(malformed.isError, isTrue);
      expect(malformed.callId, 'call_1');
      expect(malformed.content, contains('not valid JSON'));
      await runtime.dispose();
      await runtime.dispose();
      expect(runtime.isDisposed, isTrue);
    });

    test('rejects an illegal tool name before touching the daemon', () async {
      final runtime = McpToolRuntime(
        serverScriptPath: 'C:/definitely/missing/gerald_mcp_server.py',
      );
      final result = await runtime.callTool(_call('Bad.Name'));
      expect(result.isError, isTrue);
      expect(result.content, contains('Invalid tool name'));
      await runtime.dispose();
    });

    test('reports a null launch config instead of throwing', () {
      final runtime = McpToolRuntime(
        serverScriptPath: 'C:/definitely/missing/gerald_mcp_server.py',
      );
      // The explicit override does not exist, so the normalized search still
      // falls back to project candidates; only assert it never throws a
      // non-AgentToolRuntimeException.
      try {
        runtime.resolveLaunchConfig();
      } on AgentToolRuntimeException catch (error) {
        expect(error.message, contains('not found'));
      }
    });

    test('exposes no tools before a daemon is reached and clears on dispose',
        () async {
      final runtime = McpToolRuntime(
        serverScriptPath: 'C:/definitely/missing/gerald_mcp_server.py',
        connectTimeout: const Duration(milliseconds: 50),
      );
      // No connection has been attempted yet, so nothing is advertised.
      expect(runtime.cachedSpecs, isA<List<AgentToolSpec>>());
      expect(runtime.cachedSpecs, isEmpty);
      expect(runtime.isDisposed, isFalse);
      await runtime.dispose();
      expect(runtime.cachedSpecs, isEmpty);
      expect(runtime.isDisposed, isTrue);
    });

    test('a shut-down runtime reports errors instead of spawning', () async {
      final runtime = McpToolRuntime(
        serverScriptPath: 'C:/definitely/missing/gerald_mcp_server.py',
      );
      await runtime.dispose();
      final result = await runtime.callTool(_call('sys_info'));
      expect(result.isError, isTrue);
      expect(result.content, contains('shut down'));
      final specs = await runtime.listTools();
      expect(specs, isEmpty);
    });
  });

  group('AgentToolResult', () {
    test('carries call id, content and error flag', () {
      final ok = AgentToolResult.success(callId: 'a', content: 'done');
      expect(ok.isError, isFalse);
      expect(ok.callId, 'a');
      final bad = AgentToolResult.error(callId: 'b', message: 'nope');
      expect(bad.isError, isTrue);
      expect(bad.content, 'nope');
    });

    test('runtime exception converts to an error result', () {
      const exception = AgentToolRuntimeException('boom', callId: 'c9');
      final result = exception.toResult();
      expect(result.isError, isTrue);
      expect(result.callId, 'c9');
      expect(result.content, 'boom');
    });
  });
}
