// Widget tests for the hidden Ctrl+1 settings panel (`VoiceSettingsPanel`).
//
// Kept narrow, like `test/widget_service_status_note_test.dart`: the panel
// itself is pumped in isolation with an in-memory settings store and the real
// controller, so it needs no GPU scene, Win32 window or secure storage.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:gerald_overlay/agent/tool_approval_coordinator.dart';
import 'package:gerald_overlay/voice/assemblyai_stt_client.dart';
import 'package:gerald_overlay/voice/assemblyai_tts_client.dart';
import 'package:gerald_overlay/voice/audio_playback_service.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:gerald_overlay/voice/microphone_capture_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';
import 'package:gerald_overlay/ui/voice_settings_panel.dart';
import 'package:record/record.dart' show InputDevice;

Widget _host(Widget child) {
  return MaterialApp(
    theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
    home: Scaffold(backgroundColor: Colors.black, body: Center(child: child)),
  );
}

VoiceConversationController _controller(
  MemoryVoiceSettingsStore store, {
  ToolApprovalCoordinator? coordinator,
}) {
  return VoiceConversationController(
    settingsStore: store,
    approvalCoordinator: coordinator,
    sttClient: _NoopSttClient(),
    metaClient: _NoopMetaClient(),
    ttsClient: _NoopTtsClient(),
    microphone: _NoopMicrophone(),
    playback: _NoopPlayback(),
  );
}

final Finder _alwaysAllowSwitch = find.byKey(
  const ValueKey('always-allow-switch'),
);
final Finder _wakeSwitch = find.byKey(const ValueKey('wake-word-enabled-switch'));
final Finder _proceedField = find.byKey(const ValueKey('proceed-word-field'));
final Finder _thresholdField = find.byKey(const ValueKey('wake-threshold-field'));
final Finder _effectiveThresholdLabel = find.byKey(
  const ValueKey('wake-threshold-effective'),
);

Future<void> _pumpPanel(WidgetTester tester, VoiceConversationController controller) async {
  await tester.pumpWidget(
    _host(VoiceSettingsPanel(controller: controller, onClose: () {})),
  );
  await tester.pumpAndSettle();
}

/// Scrolls [target] into view and taps it.
Future<void> _tapAt(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pump();
}

Future<void> _save(WidgetTester tester) async {
  await _tapAt(tester, find.text('Save'));
  await tester.pumpAndSettle();
}

Future<void> _enterText(WidgetTester tester, Finder field, String text) async {
  await tester.ensureVisible(field);
  await tester.pumpAndSettle();
  await tester.enterText(field, text);
  await tester.pump();
}

void main() {
  group('VoiceSettingsPanel Always allow toggle', () {
    testWidgets('loads the persisted value and shows the warning label', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          alwaysAllowTools: true,
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      expect(find.text('Always allow tool actions'), findsOneWidget);
      expect(
        find.text('High-risk local tools will run without asking.'),
        findsOneWidget,
      );
      expect(tester.widget<Switch>(_alwaysAllowSwitch).value, isTrue);
    });

    testWidgets('saving the toggle persists it and preserves wake-word fields', (
      WidgetTester tester,
    ) async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeWordEnabled: false,
          wakeWord: 'hey gerald',
          proceedWord: 'dispatch',
          wakeThreshold: 0.6,
        ),
      );
      final controller = _controller(store, coordinator: coordinator);
      await controller.initialize();
      expect(coordinator.alwaysAllow, isFalse);

      await _pumpPanel(tester, controller);

      await _tapAt(tester, _alwaysAllowSwitch);
      expect(tester.widget<Switch>(_alwaysAllowSwitch).value, isTrue);

      await _save(tester);

      final saved = store.settings;
      expect(saved.alwaysAllowTools, isTrue);
      // Wake-word preferences the user did not touch survive the save
      // verbatim, including the legacy multi-word wake-word spelling.
      expect(saved.wakeWordEnabled, isFalse);
      expect(saved.wakeWord, 'hey gerald');
      expect(saved.proceedWord, 'dispatch');
      expect(saved.wakeThreshold, 0.6);
      expect(saved.assemblyAiApiKey, 'a');
      expect(saved.metaApiKey, 'm');
      // The change takes effect immediately for the approval coordinator.
      expect(coordinator.alwaysAllow, isTrue);
    });

    testWidgets('a saved-off toggle keeps the setting disabled', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(alwaysAllowTools: true),
      );
      final controller = _controller(store);

      await _pumpPanel(tester, controller);
      expect(tester.widget<Switch>(_alwaysAllowSwitch).value, isTrue);

      await _tapAt(tester, _alwaysAllowSwitch);
      await _save(tester);

      expect(store.settings.alwaysAllowTools, isFalse);
    });
  });

  group('VoiceSettingsPanel wake-word controls', () {
    testWidgets('render the wake phrase, stop/send word and sensitivity', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeWordEnabled: true,
          wakeWord: 'gerald',
          proceedWord: 'proceed',
          wakeThreshold: 0.25,
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      expect(find.text('Wake-word listener'), findsOneWidget);
      expect(find.text('Wake phrase'), findsOneWidget);
      expect(find.text('Stop/send word'), findsOneWidget);
      expect(find.text('Wake sensitivity'), findsOneWidget);

      expect(tester.widget<Switch>(_wakeSwitch).value, isTrue);
      // Only bundled keyword labels are offered — no free-text wake phrase.
      expect(find.text('Gerald'), findsOneWidget);
      expect(find.text('Hey Gerald'), findsOneWidget);
      // 7 original fields + the 3 optional helper sub-agent provider fields.
      expect(find.byType(TextField), findsNWidgets(10));
      expect(
        tester.widget<TextField>(_proceedField).controller?.text,
        'proceed',
      );
      expect(
        tester.widget<TextField>(_thresholdField).controller?.text,
        '0.25',
      );
      expect(
        tester.widget<Text>(_effectiveThresholdLabel).data,
        contains('Effective: 0.25'),
      );
    });

    testWidgets('disabling the wake listener saves wakeWordEnabled false', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);
      expect(tester.widget<Switch>(_wakeSwitch).value, isTrue);

      await _tapAt(tester, _wakeSwitch);
      expect(tester.widget<Switch>(_wakeSwitch).value, isFalse);
      await _save(tester);

      expect(store.settings.wakeWordEnabled, isFalse);
    });

    testWidgets('enabling the wake listener saves wakeWordEnabled true', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeWordEnabled: false,
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);
      expect(tester.widget<Switch>(_wakeSwitch).value, isFalse);

      await _tapAt(tester, _wakeSwitch);
      await _save(tester);

      expect(store.settings.wakeWordEnabled, isTrue);
    });

    testWidgets('choosing "Hey Gerald" saves wakeWord hey_gerald', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeWord: 'gerald',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _tapAt(tester, find.byKey(const ValueKey('wake-phrase-hey_gerald')));
      await _save(tester);

      expect(store.settings.wakeWord, 'hey_gerald');
    });

    testWidgets('choosing "Gerald" saves wakeWord gerald', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeWord: 'hey_gerald',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _tapAt(tester, find.byKey(const ValueKey('wake-phrase-gerald')));
      await _save(tester);

      expect(store.settings.wakeWord, 'gerald');
    });

    testWidgets('editing the stop/send word saves the trimmed value', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _enterText(tester, _proceedField, '  Dispatch  ');
      await _save(tester);

      expect(store.settings.proceedWord, 'Dispatch');
      expect(store.settings.normalizedProceedWord, 'dispatch');
    });

    testWidgets('a blank stop/send word falls back to the default', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          proceedWord: 'dispatch',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _enterText(tester, _proceedField, '   ');
      await _save(tester);

      expect(store.settings.proceedWord, VoiceSettings.defaultProceedWord);
    });

    testWidgets('changing sensitivity saves a clamped wakeThreshold', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      // Above the supported maximum clamps down to 0.9 and is shown as such.
      await _enterText(tester, _thresholdField, '4.2');
      expect(
        tester.widget<Text>(_effectiveThresholdLabel).data,
        contains('Effective: 0.9'),
      );
      await _save(tester);
      expect(store.settings.wakeThreshold, VoiceSettings.maxWakeThreshold);

      // Below the supported minimum clamps up to 0.05.
      await _enterText(tester, _thresholdField, '0.0001');
      expect(
        tester.widget<Text>(_effectiveThresholdLabel).data,
        contains('Effective: 0.05'),
      );
      await _save(tester);
      expect(store.settings.wakeThreshold, VoiceSettings.minWakeThreshold);
    });

    testWidgets('unparseable sensitivity falls back to the default threshold', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeThreshold: 0.6,
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _enterText(tester, _thresholdField, 'loud');
      await _save(tester);

      expect(store.settings.wakeThreshold, VoiceSettings.defaultWakeThreshold);
    });

    testWidgets('an in-range sensitivity is stored as entered', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _enterText(tester, _thresholdField, '0.42');
      await _save(tester);

      expect(store.settings.wakeThreshold, closeTo(0.42, 1e-9));
    });

    testWidgets('wake saves preserve alwaysAllowTools and every secret field', (
      WidgetTester tester,
    ) async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          metaModel: 'muse-ember-1.1',
          assemblyVoiceId: 'aai-montgomery',
          reasoningEffort: 'low',
          alwaysAllowTools: true,
        ),
      );
      final controller = _controller(store, coordinator: coordinator);
      await controller.initialize();
      expect(coordinator.alwaysAllow, isTrue);

      await _pumpPanel(tester, controller);
      expect(tester.widget<Switch>(_alwaysAllowSwitch).value, isTrue);

      await _tapAt(tester, _wakeSwitch);
      await _tapAt(tester, find.byKey(const ValueKey('wake-phrase-hey_gerald')));
      await _enterText(tester, _proceedField, 'ship it');
      await _enterText(tester, _thresholdField, '0.55');
      await _save(tester);

      final saved = store.settings;
      expect(saved.wakeWordEnabled, isFalse);
      expect(saved.wakeWord, 'hey_gerald');
      expect(saved.proceedWord, 'ship it');
      expect(saved.wakeThreshold, closeTo(0.55, 1e-9));
      // Untouched fields survive the wake-settings save.
      expect(saved.alwaysAllowTools, isTrue);
      expect(coordinator.alwaysAllow, isTrue);
      expect(saved.assemblyAiApiKey, 'a');
      expect(saved.metaApiKey, 'm');
      expect(saved.metaModel, 'muse-ember-1.1');
      expect(saved.assemblyVoiceId, 'aai-montgomery');
      expect(saved.reasoningEffort, 'low');
    });

    testWidgets('voice mode chips render with auto selected by default', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      expect(find.text('AssemblyAI voice mode'), findsOneWidget);
      expect(find.text('Auto by reply language'), findsOneWidget);
      expect(find.text('Manual voice ID'), findsOneWidget);
      expect(find.byKey(const ValueKey('voice-mode-help')), findsOneWidget);

      final autoChip = find.byKey(const ValueKey('voice-mode-auto'));
      final manualChip = find.byKey(const ValueKey('voice-mode-manual'));
      expect(
        find.descendant(of: autoChip, matching: find.byIcon(Icons.check_rounded)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: manualChip, matching: find.byIcon(Icons.check_rounded)),
        findsNothing,
      );
    });

    testWidgets('a persisted manual mode is preselected', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          assemblyVoiceMode: 'manual',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('voice-mode-manual')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('voice-mode-auto')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsNothing,
      );
    });

    testWidgets('tapping Manual voice ID and saving persists manual mode', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          assemblyVoiceId: 'aai-montgomery',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _tapAt(tester, find.byKey(const ValueKey('voice-mode-manual')));
      await _save(tester);

      expect(store.settings.assemblyVoiceMode, 'manual');
      expect(store.settings.assemblyVoiceId, 'aai-montgomery');
    });

    testWidgets('a default save preserves auto_language and the voice id', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          assemblyVoiceId: 'custom-voice',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _save(tester);

      expect(store.settings.assemblyVoiceMode, 'auto_language');
      expect(store.settings.assemblyVoiceId, 'custom-voice');
    });

    testWidgets('switching back to auto saves auto_language', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          assemblyVoiceMode: 'manual',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _tapAt(tester, find.byKey(const ValueKey('voice-mode-auto')));
      await _save(tester);

      expect(store.settings.assemblyVoiceMode, 'auto_language');
    });

    testWidgets('a persisted wake phrase is preselected in the selector', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeWord: 'hey gerald',
          wakeThreshold: 0.7,
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      // Only the persisted phrase carries the selected check mark.
      final selectedChip = find.byKey(const ValueKey('wake-phrase-hey_gerald'));
      expect(
        find.descendant(
          of: selectedChip,
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('wake-phrase-gerald')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsNothing,
      );
      expect(
        tester.widget<TextField>(_thresholdField).controller?.text,
        '0.7',
      );
    });
  });

  group('VoiceSettingsPanel speech-to-text provider', () {
    testWidgets('renders the provider chips with AssemblyAI selected', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      expect(find.text('Speech-to-text provider'), findsOneWidget);
      expect(find.text('AssemblyAI cloud'), findsOneWidget);
      expect(find.text('TinyASR local'), findsOneWidget);
      expect(find.byKey(const ValueKey('stt-provider-help')), findsOneWidget);

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('stt-provider-assemblyai')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('stt-provider-tinyasr_local')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsNothing,
      );
      // The local-language chips stay hidden while the cloud provider is on,
      // and the cloud mode adds no extra text fields.
      expect(find.text('Local language'), findsNothing);
      expect(find.byKey(const ValueKey('tinyasr-language-auto')), findsNothing);
      expect(find.byType(TextField), findsNWidgets(10));
    });

    testWidgets('tapping TinyASR local reveals the language chips', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _tapAt(
        tester,
        find.byKey(const ValueKey('stt-provider-tinyasr_local')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Local language'), findsOneWidget);
      expect(find.text('Auto'), findsOneWidget);
      expect(find.text('English'), findsOneWidget);
      expect(find.text('Spanish'), findsOneWidget);
      expect(find.text('Italian'), findsOneWidget);
      expect(find.text('Portuguese'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('tinyasr-language-help')),
        findsOneWidget,
      );
      // Auto is the default local language.
      for (final code in ['auto', 'en', 'es', 'it', 'pt']) {
        final chip = find.byKey(ValueKey('tinyasr-language-$code'));
        expect(
          find.descendant(
            of: chip,
            matching: find.byIcon(Icons.check_rounded),
          ),
          code == 'auto' ? findsOneWidget : findsNothing,
        );
      }
      // Chips only: the field count is unchanged in local mode too.
      expect(find.byType(TextField), findsNWidgets(10));
    });

    testWidgets('choosing TinyASR local and Spanish persists both', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          metaModel: 'muse-ember-1.1',
          assemblyVoiceId: 'aai-montgomery',
          assemblyVoiceMode: 'manual',
          reasoningEffort: 'low',
          wakeWordEnabled: true,
          wakeWord: 'hey_gerald',
          proceedWord: 'dispatch',
          wakeThreshold: 0.6,
          alwaysAllowTools: true,
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _tapAt(
        tester,
        find.byKey(const ValueKey('stt-provider-tinyasr_local')),
      );
      await tester.pumpAndSettle();
      await _tapAt(tester, find.byKey(const ValueKey('tinyasr-language-es')));
      await _save(tester);

      final saved = store.settings;
      expect(saved.sttProvider, VoiceSettings.sttProviderTinyAsr);
      expect(saved.usesTinyAsr, isTrue);
      expect(saved.tinyAsrLanguage, 'es');
      // Every other field survives the save untouched.
      expect(saved.assemblyAiApiKey, 'a');
      expect(saved.metaApiKey, 'm');
      expect(saved.metaModel, 'muse-ember-1.1');
      expect(saved.assemblyVoiceId, 'aai-montgomery');
      expect(saved.assemblyVoiceMode, 'manual');
      expect(saved.reasoningEffort, 'low');
      expect(saved.wakeWordEnabled, isTrue);
      expect(saved.wakeWord, 'hey_gerald');
      expect(saved.proceedWord, 'dispatch');
      expect(saved.wakeThreshold, closeTo(0.6, 1e-9));
      expect(saved.alwaysAllowTools, isTrue);
      expect(saved.tinyAsrModelPack, VoiceSettings.defaultTinyAsrModelPack);
    });

    testWidgets('a persisted TinyASR provider preselects it and its language', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          sttProvider: 'tinyasr_local',
          tinyAsrLanguage: 'it',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('stt-provider-tinyasr_local')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('tinyasr-language-it')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('tinyasr-language-auto')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsNothing,
      );

      // A plain save keeps the persisted provider/language.
      await _save(tester);
      expect(store.settings.sttProvider, 'tinyasr_local');
      expect(store.settings.tinyAsrLanguage, 'it');
    });

    testWidgets('switching back to AssemblyAI cloud saves assemblyai', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          sttProvider: 'tinyasr_local',
          tinyAsrLanguage: 'pt',
        ),
      );
      final controller = _controller(store);
      await _pumpPanel(tester, controller);

      await _tapAt(
        tester,
        find.byKey(const ValueKey('stt-provider-assemblyai')),
      );
      await _save(tester);

      expect(store.settings.sttProvider, VoiceSettings.sttProviderAssemblyAi);
      // The chosen local language is kept for a later switch back.
      expect(store.settings.tinyAsrLanguage, 'pt');
    });
  });
}

class _NoopSttClient extends AssemblyAiSttClient {
  @override
  Future<AssemblySttSession> connect({required String apiKey}) async {
    throw StateError('not used in widget tests');
  }
}

class _NoopTtsClient extends AssemblyAiTtsClient {
  @override
  Future<Uint8List> synthesizeWav({
    required String apiKey,
    required String text,
    String? voiceId,
    String? language,
  }) async {
    return Uint8List(44);
  }
}

class _NoopMicrophone implements MicrophoneCaptureService {
  @override
  Future<Stream<Uint8List>> startPcm16Stream({InputDevice? device}) async =>
      const Stream<Uint8List>.empty();

  @override
  Future<List<InputDevice>> availableInputDevices() async =>
      const <InputDevice>[];

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _NoopPlayback implements VoicePlaybackService {
  @override
  Stream<void> get completions => const Stream<void>.empty();

  @override
  Stream<Duration> get positions => const Stream<Duration>.empty();

  @override
  Stream<Duration> get durations => const Stream<Duration>.empty();

  @override
  Future<void> playWav(Uint8List bytes) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _NoopMetaClient extends MetaModelClient {
  @override
  Future<String> complete({
    required String apiKey,
    required String model,
    required List<VoiceChatMessage> messages,
    String reasoningEffort = 'minimal',
  }) async {
    return 'Spoken reply.';
  }
}
