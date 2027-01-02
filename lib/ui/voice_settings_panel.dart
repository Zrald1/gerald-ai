import 'package:material_ui/material_ui.dart';

import '../voice/voice_conversation_controller.dart';
import '../voice/voice_settings.dart';
import 'panel_tabs.dart';

/// Hidden settings surface opened with Ctrl+1.
///
/// It is intentionally compact because the companion window itself is small.
/// API keys are obscured and persisted only through secure storage.
class VoiceSettingsPanel extends StatefulWidget {
  const VoiceSettingsPanel({
    super.key,
    required this.controller,
    required this.onClose,
    this.serviceStatusNote,
  });

  final VoiceConversationController controller;
  final VoidCallback onClose;

  /// Optional read-only service status note (browser pairing hint + context
  /// folder). Never contains secrets or model-visible content.
  final Widget? serviceStatusNote;

  @override
  State<VoiceSettingsPanel> createState() => _VoiceSettingsPanelState();
}

/// Bundled wake phrases the shipped `assets/wakeword/manifest.json` actually
/// contains, as `label -> human text`. The wake-word field is a selector over
/// these labels (never free text) so the UI can only ever store a model id the
/// Wakekit ONNX bundle ships a trained head for.
const List<({String label, String title})> kWakePhraseOptions = [
  (label: 'gerald', title: 'Gerald'),
  (label: 'hey_gerald', title: 'Hey Gerald'),
];

/// Selectable local recognition languages for the bundled TinyASR pack, as
/// `code -> human text`. `auto` runs `tinylid` language detection and falls
/// back to English. Mirrors [VoiceSettings.tinyAsrLanguages] so the UI can only
/// ever store a code the shipped pack recognizes.
const List<({String code, String title})> kTinyAsrLanguageOptions = [
  (code: 'auto', title: 'Auto'),
  (code: 'en', title: 'English'),
  (code: 'es', title: 'Spanish'),
  (code: 'it', title: 'Italian'),
  (code: 'pt', title: 'Portuguese'),
];

/// Maps any persisted wake-word value onto a bundled keyword label.
///
/// `hey gerald`/`Hey Gerald`/`hey_gerald` all land on `hey_gerald`; anything
/// unrecognised falls back to [VoiceSettings.defaultWakeWord].
String normalizeWakePhraseLabel(String raw) {
  // "hey gerald", "Hey  Gerald" and "hey_gerald" all normalize to hey_gerald.
  final normalized = raw.trim().toLowerCase().replaceAll(RegExp(r'[\s_]+'), '_');
  for (final option in kWakePhraseOptions) {
    if (option.label == normalized) return option.label;
  }
  return VoiceSettings.defaultWakeWord;
}

/// Formats [value] as the clamped, three-decimal threshold the store persists,
/// so the panel never shows a value outside the supported range.
String formatWakeThreshold(double value) {
  final text = VoiceSettings.clampWakeThreshold(value).toStringAsFixed(3);
  // 0.250 -> 0.25, 0.900 -> 0.9 (keeps the field readable, not truncated).
  var trimmed = text.replaceFirst(RegExp(r'0+$'), '');
  if (trimmed.endsWith('.')) trimmed = '${trimmed}0';
  return trimmed;
}

class _VoiceSettingsPanelState extends State<VoiceSettingsPanel> {
  late final TextEditingController _assemblyKeyController;
  late final TextEditingController _metaKeyController;
  late final TextEditingController _modelController;
  late final TextEditingController _voiceController;
  late final TextEditingController _reasoningController;
  late final TextEditingController _proceedWordController;
  late final TextEditingController _wakeThresholdController;
  late final TextEditingController _subagentBaseUrlController;
  late final TextEditingController _subagentKeyController;
  late final TextEditingController _subagentModelController;
  late final TextEditingController _openAiKeyController;
  late final TextEditingController _openAiModelController;
  late final TextEditingController _anthropicKeyController;
  late final TextEditingController _anthropicModelController;
  late final TextEditingController _anthropicMaxTokensController;
  late final TextEditingController _customBaseUrlController;
  late final TextEditingController _customKeyController;
  late final TextEditingController _customModelController;

  /// Selected main-agent provider id; always one of the
  /// `VoiceSettings.mainProvider*` values.
  String _mainProvider = VoiceSettings.defaultMainProvider;
  bool _mainProviderTouchedByUser = false;

  bool _loading = true;
  bool _saving = false;
  bool _alwaysAllowTools = false;
  bool _approvalTouchedByUser = false;
  bool _wakeWordEnabled = false;

  /// Muse Realtime Voice opt-in (speech-to-speech). Only offered once a Meta
  /// API key is entered, because the mode cannot connect without one.
  bool _museRealtimeEnabled = false;
  bool _museRealtimeTouchedByUser = false;

  /// Delegation-brain selector for realtime mode: `auto` / `meta` / `custom`.
  String _museRealtimeBrain = VoiceSettings.defaultMuseRealtimeBrain;
  bool _museRealtimeBrainTouchedByUser = false;

  /// Realtime voice id (fixed per session) and the talk-over barge-in toggle.
  String _museRealtimeVoiceId = VoiceSettings.defaultMuseRealtimeVoiceId;
  bool _museRealtimeVoiceTouchedByUser = false;
  bool _museRealtimeBargeIn = true;
  bool _museRealtimeBargeInTouchedByUser = false;

  /// Selected AssemblyAI voice mode, always one of
  /// [VoiceSettings.assemblyVoiceAutoLanguage] / [VoiceSettings.assemblyVoiceManual].
  late String _assemblyVoiceMode;
  bool _voiceModeTouchedByUser = false;

  /// Selected wake phrase, always one of the bundled keyword labels in
  /// [kWakePhraseOptions].
  String _wakeWord = VoiceSettings.defaultWakeWord;
  bool _wakeTouchedByUser = false;

  /// True once the user picks a phrase. Until then [_load] / [_save] keep the
  /// persisted `wakeWord` string verbatim instead of rewriting it.
  bool _wakePhrasePickedByUser = false;

  /// Selected speech-to-text provider, always
  /// [VoiceSettings.sttProviderAssemblyAi] or [VoiceSettings.sttProviderTinyAsr].
  String _sttProvider = VoiceSettings.defaultSttProvider;
  bool _sttTouchedByUser = false;

  /// Selected TinyASR recognition language, always one of the codes in
  /// [kTinyAsrLanguageOptions].
  String _tinyAsrLanguage = VoiceSettings.defaultTinyAsrLanguage;
  String _message = '';

  /// Last settings loaded from the store. [_save] derives from this with
  /// [VoiceSettings.copyWith] so fields this panel does not edit (the wake-word
  /// preferences) are preserved instead of reset to defaults.
  VoiceSettings _loadedSettings = const VoiceSettings();

  @override
  void initState() {
    super.initState();
    final settings = widget.controller.settings;
    _loadedSettings = settings;
    _alwaysAllowTools = settings.alwaysAllowTools;
    _museRealtimeEnabled = settings.museRealtimeEnabled;
    _museRealtimeBrain = VoiceSettings.normalizeMuseRealtimeBrain(
      settings.museRealtimeBrain,
    );
    _museRealtimeVoiceId = VoiceSettings.normalizeMuseRealtimeVoiceId(
      settings.museRealtimeVoiceId,
    );
    _museRealtimeBargeIn = settings.museRealtimeBargeIn;
    _wakeWordEnabled = settings.wakeWordEnabled;
    _assemblyVoiceMode = VoiceSettings.normalizeAssemblyVoiceMode(
      settings.assemblyVoiceMode,
    );
    _wakeWord = normalizeWakePhraseLabel(settings.wakeWord);
    _sttProvider = VoiceSettings.normalizeSttProvider(settings.sttProvider);
    _tinyAsrLanguage = VoiceSettings.normalizeTinyAsrLanguage(
      settings.tinyAsrLanguage,
    );
    _assemblyKeyController = TextEditingController(text: settings.assemblyAiApiKey);
    _metaKeyController = TextEditingController(text: settings.metaApiKey);
    _modelController = TextEditingController(text: settings.metaModel);
    _voiceController = TextEditingController(text: settings.assemblyVoiceId);
    _reasoningController = TextEditingController(text: settings.reasoningEffort);
    _proceedWordController = TextEditingController(text: settings.proceedWord);
    _wakeThresholdController = TextEditingController(
      text: formatWakeThreshold(settings.wakeThreshold),
    );
    _subagentBaseUrlController = TextEditingController(
      text: settings.subagentBaseUrl,
    );
    _subagentKeyController = TextEditingController(
      text: settings.subagentApiKey,
    );
    _subagentModelController = TextEditingController(
      text: settings.subagentModel,
    );
    _mainProvider = VoiceSettings.normalizeMainProvider(
      settings.mainProvider,
    );
    _openAiKeyController = TextEditingController(text: settings.openAiApiKey);
    _openAiModelController = TextEditingController(text: settings.openAiModel);
    _anthropicKeyController = TextEditingController(
      text: settings.anthropicApiKey,
    );
    _anthropicModelController = TextEditingController(
      text: settings.anthropicModel,
    );
    _anthropicMaxTokensController = TextEditingController(
      text: settings.anthropicMaxTokens.toString(),
    );
    _customBaseUrlController = TextEditingController(
      text: settings.customProviderBaseUrl,
    );
    _customKeyController = TextEditingController(
      text: settings.customProviderApiKey,
    );
    _customModelController = TextEditingController(
      text: settings.customProviderModel,
    );
    // The sensitivity field drives a live "effective value" readout.
    _wakeThresholdController.addListener(_onThresholdEdited);
    // The Muse Realtime section is only offered while a Meta key exists, so
    // typing/clearing the key must rebuild the panel.
    _metaKeyController.addListener(_onMetaKeyEdited);
    _load();
  }

  void _onMetaKeyEdited() {
    if (!mounted) return;
    setState(() {});
  }

  void _onThresholdEdited() {
    if (!mounted) return;
    setState(() {});
  }

  /// Effective threshold for the current sensitivity field text: parsed and
  /// clamped through [VoiceSettings.parseWakeThreshold].
  double get _effectiveWakeThreshold =>
      VoiceSettings.parseWakeThreshold(_wakeThresholdController.text);

  Future<void> _load() async {
    try {
      final settings = await widget.controller.settingsStore.load();
      if (!mounted) return;
      _assemblyKeyController.text = settings.assemblyAiApiKey;
      _metaKeyController.text = settings.metaApiKey;
      _modelController.text = settings.metaModel;
      _voiceController.text = settings.assemblyVoiceId;
      _reasoningController.text = settings.reasoningEffort;
      _subagentBaseUrlController.text = settings.subagentBaseUrl;
      _subagentKeyController.text = settings.subagentApiKey;
      _subagentModelController.text = settings.subagentModel;
      _openAiKeyController.text = settings.openAiApiKey;
      _openAiModelController.text = settings.openAiModel;
      _anthropicKeyController.text = settings.anthropicApiKey;
      _anthropicModelController.text = settings.anthropicModel;
      _anthropicMaxTokensController.text = settings.anthropicMaxTokens
          .toString();
      _customBaseUrlController.text = settings.customProviderBaseUrl;
      _customKeyController.text = settings.customProviderApiKey;
      _customModelController.text = settings.customProviderModel;
      // Assigned outside setState: the controllers notify their own listeners.
      if (!_wakeTouchedByUser) {
        _proceedWordController.text = settings.proceedWord;
        _wakeThresholdController.text = formatWakeThreshold(
          settings.wakeThreshold,
        );
      }
      // Never clobber a toggle the user already flipped while loading.
      setState(() {
        _loadedSettings = settings;
        if (!_approvalTouchedByUser) {
          _alwaysAllowTools = settings.alwaysAllowTools;
        }
        if (!_museRealtimeTouchedByUser) {
          _museRealtimeEnabled = settings.museRealtimeEnabled;
        }
        if (!_museRealtimeBrainTouchedByUser) {
          _museRealtimeBrain = VoiceSettings.normalizeMuseRealtimeBrain(
            settings.museRealtimeBrain,
          );
        }
        if (!_museRealtimeVoiceTouchedByUser) {
          _museRealtimeVoiceId = VoiceSettings.normalizeMuseRealtimeVoiceId(
            settings.museRealtimeVoiceId,
          );
        }
        if (!_museRealtimeBargeInTouchedByUser) {
          _museRealtimeBargeIn = settings.museRealtimeBargeIn;
        }
        if (!_wakeTouchedByUser) {
          _wakeWordEnabled = settings.wakeWordEnabled;
          _wakeWord = normalizeWakePhraseLabel(settings.wakeWord);
        }
        if (!_voiceModeTouchedByUser) {
          _assemblyVoiceMode = VoiceSettings.normalizeAssemblyVoiceMode(
            settings.assemblyVoiceMode,
          );
        }
        // Never clobber a provider/language the user already picked while
        // the store was loading.
        if (!_sttTouchedByUser) {
          _sttProvider = VoiceSettings.normalizeSttProvider(
            settings.sttProvider,
          );
          _tinyAsrLanguage = VoiceSettings.normalizeTinyAsrLanguage(
            settings.tinyAsrLanguage,
          );
        }
        if (!_mainProviderTouchedByUser) {
          _mainProvider = VoiceSettings.normalizeMainProvider(
            settings.mainProvider,
          );
        }
      });
    } catch (error) {
      if (!mounted) return;
      _message = 'Could not load settings: $error';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _wakeThresholdController.removeListener(_onThresholdEdited);
    _metaKeyController.removeListener(_onMetaKeyEdited);
    _assemblyKeyController.dispose();
    _metaKeyController.dispose();
    _modelController.dispose();
    _voiceController.dispose();
    _reasoningController.dispose();
    _proceedWordController.dispose();
    _wakeThresholdController.dispose();
    _subagentBaseUrlController.dispose();
    _subagentKeyController.dispose();
    _subagentModelController.dispose();
    _openAiKeyController.dispose();
    _openAiModelController.dispose();
    _anthropicKeyController.dispose();
    _anthropicModelController.dispose();
    _anthropicMaxTokensController.dispose();
    _customBaseUrlController.dispose();
    _customKeyController.dispose();
    _customModelController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _message = '';
    });
    try {
      // copyWith on the loaded settings means a field this panel does not edit
      // keeps its persisted value instead of being reset to its default.
      final proceedWord = _proceedWordController.text.trim();
      await widget.controller.updateSettings(
        _loadedSettings.copyWith(
          assemblyAiApiKey: _assemblyKeyController.text.trim(),
          metaApiKey: _metaKeyController.text.trim(),
          metaModel: _modelController.text.trim().isEmpty
              ? VoiceSettings.defaultMetaModel
              : _modelController.text.trim(),
          assemblyVoiceId: _voiceController.text.trim().isEmpty
              ? VoiceSettings.defaultAssemblyVoiceId
              : _voiceController.text.trim(),
          assemblyVoiceMode: _assemblyVoiceMode,
          reasoningEffort: _reasoningController.text.trim().isEmpty
              ? VoiceSettings.defaultReasoningEffort
              : _reasoningController.text.trim(),
          // Blank stays blank: it means "use the documented worker default"
          // and the Meta credential fallback, never an empty endpoint.
          subagentBaseUrl: _subagentBaseUrlController.text.trim(),
          subagentApiKey: _subagentKeyController.text.trim(),
          subagentModel: _subagentModelController.text.trim(),
          mainProvider: _mainProvider,
          openAiApiKey: _openAiKeyController.text.trim(),
          openAiModel: _openAiModelController.text.trim().isEmpty
              ? VoiceSettings.defaultOpenAiModel
              : _openAiModelController.text.trim(),
          anthropicApiKey: _anthropicKeyController.text.trim(),
          anthropicModel: _anthropicModelController.text.trim().isEmpty
              ? VoiceSettings.defaultAnthropicModel
              : _anthropicModelController.text.trim(),
          anthropicMaxTokens: VoiceSettings.parseAnthropicMaxTokens(
            _anthropicMaxTokensController.text,
          ),
          customProviderBaseUrl: _customBaseUrlController.text.trim(),
          customProviderApiKey: _customKeyController.text.trim(),
          customProviderModel: _customModelController.text.trim(),
          alwaysAllowTools: _alwaysAllowTools,
          museRealtimeEnabled: _museRealtimeEnabled,
          museRealtimeBrain: _museRealtimeBrain,
          museRealtimeVoiceId: _museRealtimeVoiceId,
          museRealtimeBargeIn: _museRealtimeBargeIn,
          wakeWordEnabled: _wakeWordEnabled,
          // An untouched persisted phrase (e.g. a legacy "hey gerald") is kept
          // verbatim; a phrase the user picked is already a bundled label.
          wakeWord: _wakePhrasePickedByUser ? _wakeWord : _loadedSettings.wakeWord,
          // Blank falls back to the default trigger word.
          proceedWord: proceedWord.isEmpty
              ? VoiceSettings.defaultProceedWord
              : proceedWord,
          // Clamped through the shared parser: out-of-range values clamp and
          // unparseable text falls back to the default threshold.
          wakeThreshold: _effectiveWakeThreshold,
          // Normalized on the way in by `copyWith`; untouched persisted values
          // are already normalized by [VoiceSettings].
          sttProvider: _sttProvider,
          tinyAsrLanguage: _tinyAsrLanguage,
        ),
      );
      if (!mounted) return;
      setState(() => _message = 'Saved securely. Long-press Caps Lock to talk.');
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = 'Save failed: $error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Main-agent LLM provider selector plus the fields for the selected
  /// provider only.
  ///
  /// Meta is the default and stays byte-identical; the other three are
  /// Fills the OpenAI-compatible slot (the same base URL / model fields the
  /// Nebius provider resolves through) with Nebius's documented defaults, but
  /// ONLY when the field is empty: a value the user typed is never clobbered.
  void _prefillNebiusSlotIfEmpty() {
    if (_customBaseUrlController.text.trim().isEmpty) {
      _customBaseUrlController.text = VoiceSettings.nebiusDefaultBaseUrl;
    }
    if (_customModelController.text.trim().isEmpty) {
      _customModelController.text = VoiceSettings.nebiusDefaultModel;
    }
  }

  /// explicit opt-ins. Keys are always secret fields (`obscureText`) and are
  /// persisted only through the secure store — never rendered back in a log,
  /// a message or an activity string.
  Widget _buildMainProviderSection() {
    final isMeta = _mainProvider == VoiceSettings.mainProviderMeta;
    final isOpenAi = _mainProvider == VoiceSettings.mainProviderOpenAi;
    final isAnthropic = _mainProvider == VoiceSettings.mainProviderAnthropic;
    final isCustom = _mainProvider == VoiceSettings.mainProviderCustom;
    final isNebius = _mainProvider == VoiceSettings.mainProviderNebius;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _FieldShell(
          label: 'Main agent LLM provider',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _PhraseChip(
                    key: const ValueKey('main-provider-meta'),
                    title: 'Meta',
                    selected: isMeta,
                    onTap: () => setState(() {
                      _mainProvider = VoiceSettings.mainProviderMeta;
                      _mainProviderTouchedByUser = true;
                    }),
                  ),
                  _PhraseChip(
                    key: const ValueKey('main-provider-openai'),
                    title: 'OpenAI',
                    selected: isOpenAi,
                    onTap: () => setState(() {
                      _mainProvider = VoiceSettings.mainProviderOpenAi;
                      _mainProviderTouchedByUser = true;
                    }),
                  ),
                  _PhraseChip(
                    key: const ValueKey('main-provider-anthropic'),
                    title: 'Anthropic',
                    selected: isAnthropic,
                    onTap: () => setState(() {
                      _mainProvider = VoiceSettings.mainProviderAnthropic;
                      _mainProviderTouchedByUser = true;
                    }),
                  ),
                  _PhraseChip(
                    key: const ValueKey('main-provider-nebius'),
                    title: 'Nebius (DeepSeek)',
                    selected: isNebius,
                    onTap: () => setState(() {
                      _mainProvider = VoiceSettings.mainProviderNebius;
                      _mainProviderTouchedByUser = true;
                      _prefillNebiusSlotIfEmpty();
                    }),
                  ),
                  _PhraseChip(
                    key: const ValueKey('main-provider-custom'),
                    title: 'Custom',
                    selected: isCustom,
                    onTap: () => setState(() {
                      _mainProvider = VoiceSettings.mainProviderCustom;
                      _mainProviderTouchedByUser = true;
                    }),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'A provider with no key (or no base URL/model for Custom) '
                'falls back to Meta.',
                key: ValueKey('main-provider-help'),
                style: TextStyle(
                  color: Color(0xFF6E8199),
                  fontSize: 10,
                  height: 1.25,
                ),
              ),
            ],
          ),
        ),
        if (isOpenAi) ...[
          const SizedBox(height: 8),
          _SecretField(
            key: const ValueKey('openai-key-field'),
            controller: _openAiKeyController,
            label: 'OpenAI API key',
            hint: 'sk-… key from the OpenAI dashboard',
          ),
          const SizedBox(height: 8),
          _PlainField(
            key: const ValueKey('openai-model-field'),
            controller: _openAiModelController,
            label: 'OpenAI model',
            hint: VoiceSettings.defaultOpenAiModel,
          ),
        ],
        if (isAnthropic) ...[
          const SizedBox(height: 8),
          _SecretField(
            key: const ValueKey('anthropic-key-field'),
            controller: _anthropicKeyController,
            label: 'Anthropic API key',
            hint: 'sk-ant-… key from the Anthropic console',
          ),
          const SizedBox(height: 8),
          _PlainField(
            key: const ValueKey('anthropic-model-field'),
            controller: _anthropicModelController,
            label: 'Anthropic model',
            hint: VoiceSettings.defaultAnthropicModel,
          ),
          const SizedBox(height: 8),
          _PlainField(
            key: const ValueKey('anthropic-max-tokens-field'),
            controller: _anthropicMaxTokensController,
            label: 'Anthropic max tokens',
            hint: '${VoiceSettings.defaultAnthropicMaxTokens}',
          ),
        ],
        if (isCustom || isNebius) ...[
          const SizedBox(height: 8),
          _PlainField(
            key: const ValueKey('custom-provider-base-url-field'),
            controller: _customBaseUrlController,
            label: isNebius
                ? 'Nebius base URL (OpenAI-compatible)'
                : 'Custom base URL (OpenAI-compatible)',
            hint: isNebius
                ? VoiceSettings.nebiusDefaultBaseUrl
                : 'https://openrouter.ai/api/v1',
          ),
          const SizedBox(height: 8),
          _PlainField(
            key: const ValueKey('custom-provider-model-field'),
            controller: _customModelController,
            label: isNebius ? 'Nebius model' : 'Custom model',
            hint: isNebius
                ? VoiceSettings.nebiusDefaultModel
                : 'openai/gpt-6.2-sol',
          ),
          const SizedBox(height: 8),
          _SecretField(
            key: const ValueKey('custom-provider-key-field'),
            controller: _customKeyController,
            label: isNebius ? 'Nebius API key' : 'Custom API key',
            hint: isNebius
                ? 'Key from tokenfactory.nebius.com'
                : 'Blank for local endpoints that need no key',
          ),
        ],
      ],
    );
  }

  /// Optional worker sub-agent provider group.
  ///
  /// "The same architecture, a different AI provider": these three fields are
  /// configuration only. All blank = the documented default worker endpoint
  /// and model with the Meta credentials as the fallback, so an untouched
  /// install still delegates. The API key is a secret field.
  Widget _buildSubAgentSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Helper sub-agents (optional)',
          style: TextStyle(
            color: Color(0xFF9FB3C8),
            fontSize: 11,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 2),
        const Text(
          'Leave all three blank to use the default helper provider with your '
          'Meta key as the fallback.',
          style: TextStyle(
            color: Color(0xFF6E8199),
            fontSize: 10,
            height: 1.25,
          ),
        ),
        const SizedBox(height: 8),
        _PlainField(
          controller: _subagentBaseUrlController,
          label: 'Helper base URL',
          hint: 'https://api.aimlapi.com/v1',
        ),
        const SizedBox(height: 10),
        _SecretField(
          controller: _subagentKeyController,
          label: 'Helper API key',
          hint: 'Key for the helper provider (blank = Meta fallback)',
        ),
        const SizedBox(height: 10),
        _PlainField(
          controller: _subagentModelController,
          label: 'Helper model',
          hint: 'deepseek-chat',
        ),
      ],
    );
  }

  /// Compact "voice triggers" group: wake listener on/off, which bundled wake
  /// phrase is active, the stop/send word and the keyword-spotting sensitivity.
  Widget _buildWakeTriggerSection() {
    final effectiveThreshold = _effectiveWakeThreshold;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Wake-word listener',
                    style: TextStyle(
                      color: Color(0xFF9FB3C8),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Say the wake phrase to start recording. Stays off while '
                    'Gerald is listening or thinking.',
                    style: TextStyle(color: Color(0xFF6E8199), fontSize: 10, height: 1.25),
                  ),
                ],
              ),
            ),
            Switch(
              key: const ValueKey('wake-word-enabled-switch'),
              value: _wakeWordEnabled,
              onChanged: (value) => setState(() {
                _wakeWordEnabled = value;
                _wakeTouchedByUser = true;
              }),
            ),
          ],
        ),
        const SizedBox(height: 6),
        const Text(
          'Wake phrase',
          style: TextStyle(color: Color(0xFF9FB3C8), fontSize: 11, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final option in kWakePhraseOptions)
              _PhraseChip(
                key: ValueKey('wake-phrase-${option.label}'),
                title: option.title,
                selected: _wakeWord == option.label,
                onTap: () => setState(() {
                  _wakeWord = option.label;
                  _wakeTouchedByUser = true;
                  _wakePhrasePickedByUser = true;
                }),
              ),
          ],
        ),
        const SizedBox(height: 8),
        _FieldShell(
          label: 'Stop/send word',
          child: TextField(
            key: const ValueKey('proceed-word-field'),
            controller: _proceedWordController,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(color: Color(0xFFEAF6FF), fontSize: 12),
            decoration: _decoration(VoiceSettings.defaultProceedWord),
          ),
        ),
        const SizedBox(height: 8),
        _FieldShell(
          label: 'Wake sensitivity',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const ValueKey('wake-threshold-field'),
                controller: _wakeThresholdController,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                style: const TextStyle(color: Color(0xFFEAF6FF), fontSize: 12),
                decoration: _decoration(formatWakeThreshold(VoiceSettings.defaultWakeThreshold)),
              ),
              const SizedBox(height: 4),
              Text(
                'Effective: ${formatWakeThreshold(effectiveThreshold)} '
                '(${VoiceSettings.minWakeThreshold}–${VoiceSettings.maxWakeThreshold}; '
                'lower = more eager)',
                key: const ValueKey('wake-threshold-effective'),
                style: const TextStyle(color: Color(0xFF6E8199), fontSize: 10, height: 1.25),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Muse Realtime Voice opt-in group.
  ///
  /// Rendered only when a Meta API key is present: the mode connects to the
  /// Meta realtime socket with that key, so offering the toggle without it
  /// would only produce a failing turn. While it is ON the realtime model is
  /// the speech-to-text AND the voice, i.e. AssemblyAI is bypassed; local
  /// tools, approvals and the agent loop are unchanged (client-side
  /// delegation).
  Widget _buildMuseRealtimeSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Muse Realtime Voice',
                    style: TextStyle(
                      color: Color(0xFF9FB3C8),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Speech-to-speech. While on it replaces AssemblyAI '
                    'speech-to-text and text-to-speech; tools and approvals '
                    'stay the same. The mic is muted while Gerald speaks '
                    '(no talk-over barge-in; press Caps Lock to interrupt).',
                    key: ValueKey('muse-realtime-help'),
                    style: TextStyle(
                      color: Color(0xFF6E8199),
                      fontSize: 10,
                      height: 1.25,
                    ),
                  ),
                ],
              ),
            ),
            Switch(
              key: const ValueKey('muse-realtime-switch'),
              value: _museRealtimeEnabled,
              onChanged: (value) => setState(() {
                _museRealtimeEnabled = value;
                _museRealtimeTouchedByUser = true;
              }),
            ),
          ],
        ),
        const SizedBox(height: 8),
        // Which brain executes DELEGATED work (the agent turn + its tools).
        // The realtime voice transport itself always uses the Meta key.
        _FieldShell(
          label: 'Realtime brain',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  // Labels are deliberately short (<= 14 chars): the panel is
                  // only 334 px wide and the explanatory text lives in the hint
                  // line below, never inside a chip. It is NOT bare "Auto": that
                  // collides with the TinyASR language "Auto" chip, which sits
                  // in the same panel and is matched by label in the tests.
                  _PhraseChip(
                    key: const ValueKey('realtime-brain-auto'),
                    title: 'Auto (main)',
                    selected:
                        _museRealtimeBrain == VoiceSettings.museRealtimeBrainAuto,
                    onTap: () => setState(() {
                      _museRealtimeBrain = VoiceSettings.museRealtimeBrainAuto;
                      _museRealtimeBrainTouchedByUser = true;
                    }),
                  ),
                  _PhraseChip(
                    key: const ValueKey('realtime-brain-meta'),
                    title: 'Ember 1.1',
                    selected:
                        _museRealtimeBrain == VoiceSettings.museRealtimeBrainMeta,
                    onTap: () => setState(() {
                      _museRealtimeBrain = VoiceSettings.museRealtimeBrainMeta;
                      _museRealtimeBrainTouchedByUser = true;
                    }),
                  ),
                  _PhraseChip(
                    key: const ValueKey('realtime-brain-custom'),
                    title: 'Custom / Nebius',
                    selected: _museRealtimeBrain ==
                        VoiceSettings.museRealtimeBrainCustom,
                    onTap: () => setState(() {
                      _museRealtimeBrain = VoiceSettings.museRealtimeBrainCustom;
                      _museRealtimeBrainTouchedByUser = true;
                    }),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'Tool execution brain for realtime mode. Auto follows the main '
                'provider. Nebius: pick Nebius (DeepSeek) as provider, paste '
                'your key, then choose Custom / Nebius here.',
                key: ValueKey('realtime-brain-help'),
                style: TextStyle(
                  color: Color(0xFF6E8199),
                  fontSize: 10,
                  height: 1.25,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        // Voice id: fixed per session (handshake only), so a new session picks
        // the change up. Only documented table ids are offered — an unknown id
        // silently falls back to jade server-side.
        _FieldShell(
          label: 'Realtime voice',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final option in VoiceSettings.museRealtimeVoiceOptions)
                    _PhraseChip(
                      key: ValueKey('realtime-voice-${option.id}'),
                      title: option.id,
                      selected: _museRealtimeVoiceId == option.id,
                      onTap: () => setState(() {
                        _museRealtimeVoiceId = option.id;
                        _museRealtimeVoiceTouchedByUser = true;
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                'Current: $_museRealtimeVoiceId — '
                '${_museRealtimeVoiceToneHint(_museRealtimeVoiceId)}. '
                'Fixed per session; reconnect to switch.',
                key: const ValueKey('realtime-voice-help'),
                style: const TextStyle(
                  color: Color(0xFF6E8199),
                  fontSize: 10,
                  height: 1.25,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Allow interrupting while speaking',
                    style: TextStyle(
                      color: Color(0xFF9FB3C8),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Talk over Gerald to cut the reply off. Off = the mic is '
                    'muted while he speaks (no echo, but no talk-over either). '
                    'If speakers are loud, raise volume or turn this off.',
                    key: ValueKey('realtime-barge-in-help'),
                    style: TextStyle(
                      color: Color(0xFF6E8199),
                      fontSize: 10,
                      height: 1.25,
                    ),
                  ),
                ],
              ),
            ),
            Switch(
              key: const ValueKey('realtime-barge-in-switch'),
              value: _museRealtimeBargeIn,
              onChanged: (value) => setState(() {
                _museRealtimeBargeIn = value;
                _museRealtimeBargeInTouchedByUser = true;
              }),
            ),
          ],
        ),
      ],
    );
  }

  /// Tone hint for the selected realtime voice, from the documented table.
  static String _museRealtimeVoiceToneHint(String id) {
    for (final option in VoiceSettings.museRealtimeVoiceOptions) {
      if (option.id == id) {
        return option.gender == 'M'
            ? 'masculine, ${option.label.toLowerCase()}'
            : 'feminine, ${option.label.toLowerCase()}';
      }
    }
    return VoiceSettings.defaultMuseRealtimeVoiceId;
  }

  /// Compact speech-to-text provider selector: AssemblyAI cloud (default,
  /// unchanged) vs local TinyASR. When TinyASR is selected the recognition
  /// language chips are revealed; `Auto` runs `tinylid` detection.
  Widget _buildSttProviderSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _FieldShell(
          label: 'Speech-to-text provider',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _PhraseChip(
                    key: const ValueKey('stt-provider-assemblyai'),
                    title: 'AssemblyAI cloud',
                    selected: _sttProvider == VoiceSettings.sttProviderAssemblyAi,
                    onTap: () => setState(() {
                      _sttProvider = VoiceSettings.sttProviderAssemblyAi;
                      _sttTouchedByUser = true;
                    }),
                  ),
                  _PhraseChip(
                    key: const ValueKey('stt-provider-tinyasr_local'),
                    title: 'TinyASR local',
                    selected: _sttProvider == VoiceSettings.sttProviderTinyAsr,
                    onTap: () => setState(() {
                      _sttProvider = VoiceSettings.sttProviderTinyAsr;
                      _sttTouchedByUser = true;
                    }),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'AssemblyAI sends audio to the cloud; TinyASR runs on this PC '
                'and needs no speech key.',
                key: ValueKey('stt-provider-help'),
                style: TextStyle(
                  color: Color(0xFF6E8199),
                  fontSize: 10,
                  height: 1.25,
                ),
              ),
            ],
          ),
        ),
        if (_sttProvider == VoiceSettings.sttProviderTinyAsr) ...[
          const SizedBox(height: 8),
          _FieldShell(
            label: 'Local language',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final option in kTinyAsrLanguageOptions)
                      _PhraseChip(
                        key: ValueKey('tinyasr-language-${option.code}'),
                        title: option.title,
                        selected: _tinyAsrLanguage == option.code,
                        onTap: () => setState(() {
                          _tinyAsrLanguage = option.code;
                          _sttTouchedByUser = true;
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                const Text(
                  'Auto detects the spoken language (tinylid) and falls back '
                  'to English.',
                  key: ValueKey('tinyasr-language-help'),
                  style: TextStyle(
                    color: Color(0xFF6E8199),
                    fontSize: 10,
                    height: 1.25,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  /// Compact AssemblyAI voice-mode selector: auto-by-reply-language vs a
  /// manual voice id. The voice id field above stays editable because it is
  /// still used for English replies, manual mode and low-confidence fallbacks.
  Widget _buildAssemblyVoiceModeSection() {
    return _FieldShell(
      label: 'AssemblyAI voice mode',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _PhraseChip(
                key: const ValueKey('voice-mode-auto'),
                title: 'Auto by reply language',
                selected:
                    _assemblyVoiceMode == VoiceSettings.assemblyVoiceAutoLanguage,
                onTap: () => setState(() {
                  _assemblyVoiceMode = VoiceSettings.assemblyVoiceAutoLanguage;
                  _voiceModeTouchedByUser = true;
                }),
              ),
              _PhraseChip(
                key: const ValueKey('voice-mode-manual'),
                title: 'Manual voice ID',
                selected: _assemblyVoiceMode == VoiceSettings.assemblyVoiceManual,
                onTap: () => setState(() {
                  _assemblyVoiceMode = VoiceSettings.assemblyVoiceManual;
                  _voiceModeTouchedByUser = true;
                }),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const Text(
            'Auto uses AssemblyAI\'s default voice for supported non-English '
            'replies (Japanese, Spanish, …) by sending the reply language. '
            'English replies, fallbacks and Manual use the voice ID above.',
            key: ValueKey('voice-mode-help'),
            style: TextStyle(color: Color(0xFF6E8199), fontSize: 10, height: 1.25),
          ),
        ],
      ),
    );
  }

  /// The original voice-settings surface, unchanged in content, now
  /// living as the Settings tab of the control center.
  Widget _buildSettingsBody() {
    return SingleChildScrollView(
              padding: const EdgeInsets.all(14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.settings_rounded, color: Color(0xFF65E8FF), size: 18),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Gerald Voice Settings',
                          style: TextStyle(
                            color: Color(0xFFEAF6FF),
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: widget.onClose,
                        icon: const Icon(Icons.close_rounded, color: Color(0xFFB8C7D9), size: 18),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Ctrl+1 toggles this panel. Long-press Caps Lock to listen; press Caps Lock again to send.',
                    style: TextStyle(color: Color(0xFF9FB3C8), fontSize: 11, height: 1.3),
                  ),
                  const SizedBox(height: 2),
                  const Text(
                    'With the wake-word listener on, saying the wake phrase starts recording and the stop/send word sends it.',
                    style: TextStyle(color: Color(0xFF6E8199), fontSize: 10, height: 1.25),
                  ),
                  const SizedBox(height: 12),
                  if (_loading) const LinearProgressIndicator(minHeight: 2),
                  // Always-allow sits at the top, right below the help text, so
                  // the toggle is visible without scrolling past the API keys.
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Always allow tool actions',
                              style: TextStyle(
                                color: Color(0xFF9FB3C8),
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'High-risk local tools will run without asking.',
                              style: TextStyle(
                                color: Color(0xFFFFD166),
                                fontSize: 10,
                                height: 1.25,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        key: const ValueKey('always-allow-switch'),
                        value: _alwaysAllowTools,
                        onChanged: (value) => setState(() {
                          _alwaysAllowTools = value;
                          _approvalTouchedByUser = true;
                        }),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _buildWakeTriggerSection(),
                  const SizedBox(height: 10),
                  _buildSttProviderSection(),
                  const SizedBox(height: 10),
                  _buildMainProviderSection(),
                  // Only offered once a Meta API key exists (typed here or
                  // already persisted).
                  if (_metaKeyController.text.trim().isNotEmpty) ...[
                    const SizedBox(height: 10),
                    _buildMuseRealtimeSection(),
                  ],
                  const SizedBox(height: 10),
                  _SecretField(
                    controller: _assemblyKeyController,
                    label: 'AssemblyAI API key',
                    hint: 'Required for speech-to-text and text-to-speech',
                  ),
                  const SizedBox(height: 10),
                  _SecretField(
                    controller: _metaKeyController,
                    label: 'Meta Model API key',
                    hint: 'LLM_… key from the Meta Model API dashboard',
                  ),
                  const SizedBox(height: 10),
                  _PlainField(controller: _modelController, label: 'Meta model', hint: VoiceSettings.defaultMetaModel),
                  const SizedBox(height: 10),
                  _PlainField(controller: _voiceController, label: 'AssemblyAI voice', hint: VoiceSettings.defaultAssemblyVoiceId),
                  const SizedBox(height: 10),
                  _buildAssemblyVoiceModeSection(),
                  const SizedBox(height: 10),
                  _PlainField(controller: _reasoningController, label: 'Reasoning effort', hint: 'minimal / low / medium / high / max'),
                  const SizedBox(height: 10),
                  _buildSubAgentSection(),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _saving ? null : _save,
                          icon: const Icon(Icons.save_rounded, size: 17),
                          label: Text(_saving ? 'Saving…' : 'Save'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: widget.onClose,
                        child: const Text('Close'),
                      ),
                    ],
                  ),
                  if (_message.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      _message,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: _message.startsWith('Saved') ? const Color(0xFF8EF0AE) : const Color(0xFFFFAAB7),
                        fontSize: 11,
                        height: 1.25,
                      ),
                    ),
                  ],
                  if (widget.serviceStatusNote != null) ...[
                    const SizedBox(height: 10),
                    widget.serviceStatusNote!,
                  ],
                ],
              ),
            );
  }

  /// Active control-center tab index into [_tabLabels].
  int _activeTab = 0;

  static const List<IconData> _tabIcons = <IconData>[
    Icons.settings_rounded,
    Icons.auto_awesome,
    Icons.psychology_rounded,
    Icons.history_rounded,
  ];
  static const List<String> _tabLabels = <String>[
    'Settings',
    'Skills',
    'Memory',
    'History',
  ];

  Widget _buildTabRail() {
    return SizedBox(
      width: 108,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 12),
          for (var index = 0; index < _tabLabels.length; index++)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => setState(() => _activeTab = index),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                  decoration: BoxDecoration(
                    color: _activeTab == index
                        ? const Color(0x3359E1FF)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        _tabIcons[index],
                        size: 15,
                        color: _activeTab == index
                            ? const Color(0xFF65E8FF)
                            : const Color(0xFF9FB3C8),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          _tabLabels[index],
                          style: TextStyle(
                            color: _activeTab == index
                                ? const Color(0xFF65E8FF)
                                : const Color(0xFFB8C7D9),
                            fontSize: 11.5,
                            fontWeight: _activeTab == index
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.all(8),
            child: TextButton.icon(
              onPressed: widget.onClose,
              icon: const Icon(Icons.close_rounded,
                  size: 14, color: Color(0xFFB8C7D9)),
              label: const Text(
                'Close',
                style: TextStyle(color: Color(0xFFB8C7D9), fontSize: 11),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveTab() {
    switch (_activeTab) {
      case 1:
        return Padding(
          padding: const EdgeInsets.all(12),
          child: SkillsTab(controller: widget.controller),
        );
      case 2:
        return const Padding(
          padding: EdgeInsets.all(12),
          child: MemoryTab(),
        );
      case 3:
        return const Padding(
          padding: EdgeInsets.all(12),
          child: HistoryTab(),
        );
      default:
        return _buildSettingsBody();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 940, maxHeight: 700),
        child: Material(
          color: Colors.transparent,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xF5161D2B), Color(0xF50B0F18)],
              ),
              border: Border.all(color: const Color(0x6659E1FF)),
              boxShadow: const [
                BoxShadow(color: Color(0xAA000000), blurRadius: 24, offset: Offset(0, 10)),
                BoxShadow(color: Color(0x2259E1FF), blurRadius: 18, spreadRadius: 1),
              ],
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildTabRail(),
                Container(
                  width: 1,
                  margin: const EdgeInsets.only(right: 12),
                  color: const Color(0x3359E1FF),
                ),
                Expanded(child: _buildActiveTab()),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SecretField extends StatelessWidget {
  const _SecretField({
    super.key,
    required this.controller,
    required this.label,
    required this.hint,
  });

  final TextEditingController controller;
  final String label;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return _FieldShell(
      label: label,
      child: TextField(
        controller: controller,
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
        style: const TextStyle(color: Color(0xFFEAF6FF), fontSize: 12),
        decoration: _decoration(hint),
      ),
    );
  }
}

class _PlainField extends StatelessWidget {
  const _PlainField({
    super.key,
    required this.controller,
    required this.label,
    required this.hint,
  });

  final TextEditingController controller;
  final String label;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return _FieldShell(
      label: label,
      child: TextField(
        controller: controller,
        autocorrect: false,
        enableSuggestions: false,
        style: const TextStyle(color: Color(0xFFEAF6FF), fontSize: 12),
        decoration: _decoration(hint),
      ),
    );
  }
}

/// Selectable look-alike for a bundled wake phrase. A `GestureDetector` keeps
/// the panel free of extra Material state layers and metrics.
class _PhraseChip extends StatelessWidget {
  const _PhraseChip({
    super.key,
    required this.title,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: selected ? const Color(0x3359E1FF) : const Color(0x66101926),
            border: Border.all(
              color: selected ? const Color(0xFF59E1FF) : const Color(0x334E6B86),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (selected) ...[
                const Icon(Icons.check_rounded, size: 13, color: Color(0xFF65E8FF)),
                const SizedBox(width: 4),
              ],
              // A chip label must never overflow the panel: a Wrap gives the
              // chip the full row width as its max constraint, but a single
              // label wider than that would blow out the Row. Flexible makes
              // the label take whatever is left and ellipsize instead.
              Flexible(
                child: Text(
                  title,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? const Color(0xFFEAF6FF) : const Color(0xFF9FB3C8),
                    fontSize: 11,
                    fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FieldShell extends StatelessWidget {
  const _FieldShell({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(color: Color(0xFF9FB3C8), fontSize: 11, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 4),
        child,
      ],
    );
  }
}

InputDecoration _decoration(String hint) {
  return InputDecoration(
    isDense: true,
    hintText: hint,
    hintStyle: const TextStyle(color: Color(0xFF5F7288), fontSize: 11),
    filled: true,
    fillColor: const Color(0x66101926),
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: Color(0x334E6B86)),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: Color(0xFF59E1FF)),
    ),
  );
}
