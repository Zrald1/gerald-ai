import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'stt_client.dart';

/// Parsed event from AssemblyAI's realtime transcription socket.
class AssemblySttEvent {
  const AssemblySttEvent({
    required this.type,
    this.transcript = '',
    this.endOfTurn = false,
    this.error = '',
  });

  final String type;
  final String transcript;
  final bool endOfTurn;
  final String error;

  bool get isTurn => type == 'Turn';
  bool get isError => type == 'Error';
}

abstract class AssemblySttSession {
  Stream<AssemblySttEvent> get events;
  void sendAudio(Uint8List bytes);
  Future<void> forceEndpoint();
  Future<void> terminate();
}

/// Minimal realtime AssemblyAI client.
///
/// Wire facts implemented here come from the official v3 streaming API:
/// binary audio frames are raw PCM (no JSON/base64), while control messages
/// are JSON text frames.
class AssemblyAiSttClient implements SttClient {
  AssemblyAiSttClient({
    this.endpoint = 'wss://streaming.assemblyai.com/v3/ws',
    this.connectTimeout = const Duration(seconds: 12),
  });

  final String endpoint;
  final Duration connectTimeout;

  /// Connects to the realtime socket. The AssemblyAI model auto-detects the
  /// spoken language, so this stays on the legacy [SttClient] signature
  /// (no `language` parameter); local TinyASR uses [LanguageSttClient].
  @override
  Future<AssemblySttSession> connect({required String apiKey}) async {
    final uri = Uri.parse(endpoint).replace(
      queryParameters: {
        'sample_rate': '16000',
        'encoding': 'pcm_s16le',
        'speech_model': 'assemblyai-stt-3-7-realtime-agent',
      },
    );
    final channel = IOWebSocketChannel.connect(
      uri,
      headers: {'Authorization': apiKey.trim()},
      pingInterval: const Duration(seconds: 10),
      connectTimeout: connectTimeout,
    );
    return _AssemblySttSession(channel);
  }

  /// Visible for tests: converts one websocket message into a typed event.
  static AssemblySttEvent? parseMessage(Object? message) {
    String text;
    if (message is String) {
      text = message;
    } else if (message is List<int>) {
      text = utf8.decode(message, allowMalformed: true);
    } else {
      return null;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    final map = decoded.cast<Object?, Object?>();
    final type = map['type']?.toString() ?? '';
    if (type.isEmpty) return null;
    return AssemblySttEvent(
      type: type,
      transcript: map['transcript']?.toString() ?? '',
      endOfTurn: map['end_of_turn'] == true,
      error: (map['error'] ?? map['detail'] ?? '').toString(),
    );
  }
}

class _AssemblySttSession implements AssemblySttSession {
  _AssemblySttSession(this._channel);

  final WebSocketChannel _channel;
  bool _terminated = false;

  @override
  Stream<AssemblySttEvent> get events => _channel.stream
      .map(AssemblyAiSttClient.parseMessage)
      .where((event) => event != null)
      .cast<AssemblySttEvent>();

  @override
  void sendAudio(Uint8List bytes) {
    if (_terminated || bytes.isEmpty) return;
    _channel.sink.add(bytes);
  }

  @override
  Future<void> forceEndpoint() async {
    if (_terminated) return;
    _channel.sink.add(jsonEncode({'type': 'ForceEndpoint'}));
  }

  @override
  Future<void> terminate() async {
    if (_terminated) return;
    _terminated = true;
    try {
      _channel.sink.add(jsonEncode({'type': 'Terminate'}));
    } finally {
      await _channel.sink.close();
    }
  }
}
