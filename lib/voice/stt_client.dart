import 'assemblyai_stt_client.dart';

/// Provider ids persisted in [VoiceSettings.sttProvider].
///
/// * [kSttProviderAssemblyAi] — cloud realtime STT (default, unchanged).
/// * [kSttProviderTinyAsr] — local TinyASR STT through `gerald_tinyasr_bridge.dll`.
const String kSttProviderAssemblyAi = 'assemblyai';
const String kSttProviderTinyAsr = 'tinyasr_local';

/// Legacy STT provider contract: the exact signature the cloud client and all
/// existing test fakes already implement (`connect({required String apiKey})`).
///
/// Keep this signature byte-for-byte stable: Dart rejects an override that
/// drops an optional named parameter from the overridden method, so a fake in
/// a test that overrides `connect({required String apiKey})` would stop
/// compiling if `language` were added here.
abstract class SttClient {
  Future<AssemblySttSession> connect({required String apiKey});
}

/// Provider contract for clients that also take a recognition language
/// (`'auto'` or a code such as `'en'`/`'es'`).
///
/// The cloud AssemblyAI socket ignores the language (it auto-detects), so
/// [AssemblyAiSttClient] intentionally stays on [SttClient]. Local TinyASR
/// requires exactly one language per session, so it implements this wider
/// contract. Callers select it with `client is LanguageSttClient`.
abstract class LanguageSttClient implements SttClient {
  @override
  Future<AssemblySttSession> connect({
    required String apiKey,
    String language = 'auto',
  });
}
