import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Buffered AssemblyAI text-to-speech client.
///
/// v1 deliberately uses the HTTP API with `container: wav` and
/// `stream: false`: Gerald already has a complete assistant reply, so one
/// complete WAV is simpler and more reliable than incremental websocket audio.
class AssemblyAiTtsClient {
  AssemblyAiTtsClient({
    http.Client? httpClient,
    this.baseUrl = 'https://tts.us.assemblyai.com',
    this.timeout = const Duration(seconds: 35),
  }) : _httpClient = httpClient ?? http.Client();

  final String baseUrl;
  final Duration timeout;
  final http.Client _httpClient;

  /// Synthesizes [text] as a complete WAV.
  ///
  /// [voiceId] and [language] are both optional on the AssemblyAI HTTP API:
  /// - a non-empty [voiceId] pins a specific library/cloned voice;
  /// - a non-empty [language] (full English language name, e.g. `Spanish`)
  ///   tells AssemblyAI which language the text is in;
  /// - omitting both lets AssemblyAI use the default voice for the language.
  ///
  /// Empty/blank values are left out of the JSON body entirely so the wire
  /// format stays byte-for-byte identical to the pre-language-mode contract
  /// for the fixed-voice (manual / English / fallback) paths.
  Future<Uint8List> synthesizeWav({
    required String apiKey,
    required String text,
    String? voiceId,
    String? language,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const AssemblyTtsException('Cannot synthesize empty text.');
    }
    final body = <String, Object?>{
      'text': trimmed,
      if (voiceId != null && voiceId.trim().isNotEmpty)
        'voice_id': voiceId.trim(),
      if (language != null && language.trim().isNotEmpty)
        'language': language.trim(),
      'container': 'wav',
      'stream': false,
    };
    final response = await _httpClient
        .post(
          Uri.parse('$baseUrl/v1/speech'),
          headers: {
            'Authorization': apiKey.trim(),
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body),
        )
        .timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AssemblyTtsException(
        'AssemblyAI TTS failed (${response.statusCode}): ${_briefBody(response.body)}',
      );
    }
    if (response.bodyBytes.length < 44) {
      throw const AssemblyTtsException('AssemblyAI TTS returned an incomplete WAV.');
    }
    return response.bodyBytes;
  }

  static String _briefBody(String body) {
    final compact = body.replaceAll(RegExp(r'\s+'), ' ').trim();
    return compact.length <= 240 ? compact : '${compact.substring(0, 240)}…';
  }
}

class AssemblyTtsException implements Exception {
  const AssemblyTtsException(this.message);
  final String message;

  @override
  String toString() => message;
}
