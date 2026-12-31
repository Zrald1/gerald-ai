// Widget tests for the main-agent provider section of the Ctrl+1 panel.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:gerald_overlay/voice/assemblyai_stt_client.dart';
import 'package:gerald_overlay/voice/assemblyai_tts_client.dart';
import 'package:gerald_overlay/voice/audio_playback_service.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:gerald_overlay/voice/microphone_capture_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';
import 'package:gerald_overlay/ui/voice_settings_panel.dart';
import 'package:record/record.dart' show InputDevice;

Widget _host(Widget child) => MaterialApp(
  theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
  home: Scaffold(backgroundColor: Colors.black, body: Center(child: child)),
);

VoiceConversationController _controller(MemoryVoiceSettingsStore store) =>
    VoiceConversationController(
      settingsStore: store,
      sttClient: _NoopStt(),
      metaClient: _NoopMeta(),
      ttsClient: _NoopTts(),
      microphone: _NoopMic(),
      playback: _NoopPlayback(),
    );

Future<void> _pump(WidgetTester tester, VoiceConversationController c) async {
  await tester.pumpWidget(
    _host(VoiceSettingsPanel(controller: c, onClose: () {})),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pump();
}

Future<void> _save(WidgetTester tester) async {
  await _tap(tester, find.text('Save'));
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, Finder field, String text) async {
  await tester.ensureVisible(field);
  await tester.pumpAndSettle();
  await tester.enterText(field, text);
  await tester.pump();
}

void main() {
  group('Main agent provider section', () {
    testWidgets('renders the four chips with Meta selected by default', (
      tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      await _pump(tester, _controller(store));

      expect(find.text('Main agent LLM provider'), findsOneWidget);
      expect(find.byKey(const ValueKey('main-provider-help')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('main-provider-meta')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      // Meta selection reveals none of the other providers' fields.
      expect(find.byKey(const ValueKey('openai-key-field')), findsNothing);
      expect(find.byKey(const ValueKey('anthropic-key-field')), findsNothing);
      expect(
        find.byKey(const ValueKey('custom-provider-base-url-field')),
        findsNothing,
      );
      // Field count is unchanged in the default state.
      expect(find.byType(TextField), findsNWidgets(10));
    });

    testWidgets('choosing OpenAI reveals key + model and persists them', (
      tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      await _pump(tester, _controller(store));

      await _tap(tester, find.byKey(const ValueKey('main-provider-openai')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('openai-key-field')), findsOneWidget);
      expect(find.byKey(const ValueKey('openai-model-field')), findsOneWidget);

      await _enter(
        tester,
        find.byKey(const ValueKey('openai-key-field')),
        'sk-live-secret',
      );
      await _enter(
        tester,
        find.byKey(const ValueKey('openai-model-field')),
        'gpt-6.2-sol',
      );
      await _save(tester);

      final saved = store.settings;
      expect(saved.mainProvider, VoiceSettings.mainProviderOpenAi);
      expect(saved.openAiApiKey, 'sk-live-secret');
      expect(saved.openAiModel, 'gpt-6.2-sol');
      // Untouched providers keep their defaults, and the key is written only
      // into the settings object (the store owns secure persistence).
      expect(saved.anthropicApiKey, '');
      expect(saved.metaApiKey, 'm');
      // The key field stays obscured: never rendered in plain text.
      // The key sits on the `_SecretField` wrapper, so descend into the
      // TextField it builds before reading `obscureText`.
      final keyTextField = find.descendant(
        of: find.byKey(const ValueKey('openai-key-field')),
        matching: find.byType(TextField),
      );
      expect(keyTextField, findsOneWidget);
      expect(tester.widget<TextField>(keyTextField).obscureText, isTrue);
    });

    testWidgets('choosing Anthropic reveals key, model and max tokens', (
      tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      await _pump(tester, _controller(store));

      await _tap(tester, find.byKey(const ValueKey('main-provider-anthropic')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anthropic-key-field')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('anthropic-model-field')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('anthropic-max-tokens-field')),
        findsOneWidget,
      );

      await _enter(
        tester,
        find.byKey(const ValueKey('anthropic-key-field')),
        'sk-ant-secret',
      );
      await _enter(
        tester,
        find.byKey(const ValueKey('anthropic-max-tokens-field')),
        '99999999',
      );
      await _save(tester);

      final saved = store.settings;
      expect(saved.mainProvider, VoiceSettings.mainProviderAnthropic);
      expect(saved.anthropicApiKey, 'sk-ant-secret');
      expect(saved.anthropicModel, VoiceSettings.defaultAnthropicModel);
      // Out-of-range max_tokens is clamped, never stored raw.
      expect(saved.anthropicMaxTokens, VoiceSettings.maxAnthropicMaxTokens);
    });

    testWidgets('choosing Custom reveals base URL + model + key', (
      tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      await _pump(tester, _controller(store));

      await _tap(tester, find.byKey(const ValueKey('main-provider-custom')));
      await tester.pumpAndSettle();
      await _enter(
        tester,
        find.byKey(const ValueKey('custom-provider-base-url-field')),
        'https://openrouter.ai/api/v1',
      );
      await _enter(
        tester,
        find.byKey(const ValueKey('custom-provider-model-field')),
        'openai/gpt-6.2-sol',
      );
      await _enter(
        tester,
        find.byKey(const ValueKey('custom-provider-key-field')),
        'or-secret',
      );
      await _save(tester);

      final saved = store.settings;
      expect(saved.mainProvider, VoiceSettings.mainProviderCustom);
      expect(saved.customProviderBaseUrl, 'https://openrouter.ai/api/v1');
      expect(saved.customProviderModel, 'openai/gpt-6.2-sol');
      expect(saved.customProviderApiKey, 'or-secret');
    });

    testWidgets('a persisted provider is preselected and survives a save', (
      tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          mainProvider: 'anthropic',
          anthropicApiKey: 'ant',
        ),
      );
      await _pump(tester, _controller(store));

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('main-provider-anthropic')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      await _save(tester);
      expect(store.settings.mainProvider, 'anthropic');
      expect(store.settings.anthropicApiKey, 'ant');

      // Switching back to Meta persists meta and keeps the other keys.
      await _tap(tester, find.byKey(const ValueKey('main-provider-meta')));
      await _save(tester);
      expect(store.settings.mainProvider, 'meta');
      expect(store.settings.anthropicApiKey, 'ant');
      expect(store.settings.metaApiKey, 'm');
    });
  });
}

class _NoopStt extends AssemblyAiSttClient {
  @override
  Future<AssemblySttSession> connect({required String apiKey}) async {
    throw StateError('unused');
  }
}

class _NoopTts extends AssemblyAiTtsClient {
  @override
  Future<Uint8List> synthesizeWav({
    required String apiKey,
    required String text,
    String? voiceId,
    String? language,
  }) async => Uint8List(44);
}

class _NoopMic implements MicrophoneCaptureService {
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

class _NoopMeta extends MetaModelClient {
  @override
  Future<String> complete({
    required String apiKey,
    required String model,
    required List<VoiceChatMessage> messages,
    String reasoningEffort = 'minimal',
  }) async => 'Spoken reply.';
}
