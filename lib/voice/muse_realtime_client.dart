import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Muse Realtime Voice wire constants (verified from
/// https://dev.meta.ai/docs/muse-realtime-voice).
const String kMuseRealtimeEndpoint = 'wss://api.meta.ai/v1/voice/realtime';
const String kMuseRealtimeModel = 'muse-realtime-voice-1.0';

/// 16-bit PCM mono at 24 kHz, base64-encoded inside events.
const int kMuseRealtimeSampleRate = 24000;

/// Endpointing delay choices accepted by the server.
const int kMuseRealtimeEndpointingDelayMs = 600;

/// Connection state surfaced to the overlay.
enum MuseRealtimeConnectionState {
  idle,
  connecting,
  connected,
  reconnecting,
  failed,
  closed,
}

/// Typed failure. Never carries the API key or audio content.
class MuseRealtimeException implements Exception {
  const MuseRealtimeException(this.message, {this.code, this.serverEventId = ''});

  final String message;

  /// Server close code (`1000`/`1008`/`1011`/`1013`) when known.
  final int? code;

  /// `error.event_id` naming the client event that was rejected, if any.
  final String serverEventId;

  @override
  String toString() => 'MuseRealtimeException($message)';
}

/// A rejected handshake (bad/missing key, bad settings). Never retried.
class MuseRealtimeHandshakeException extends MuseRealtimeException {
  const MuseRealtimeHandshakeException(
    String message, {
    int? code,
    this.param,
  }) : super(message, code: code);

  /// `error.param` naming the offending handshake field, e.g.
  /// `authorization.access_token`.
  final String? param;
}

/// Pure protocol codec: envelope, handshake, base64 audio.
class MuseRealtimeCodec {
  MuseRealtimeCodec._();

  static final Random _random = Random.secure();

  /// `evt_<hex>` per the spec's client event envelope.
  static String newEventId() {
    final buffer = StringBuffer('evt_');
    for (var i = 0; i < 16; i++) {
      buffer.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  /// The handshake frame: the FIRST JSON text frame on the socket, not an
  /// enveloped event.
  static Map<String, Object?> handshakeMap({
    required String apiKey,
    required String model,
    required String instructions,
    required String delegationInstructions,
    int inputRate = kMuseRealtimeSampleRate,
    int outputRate = kMuseRealtimeSampleRate,
    int endpointingDelayMs = kMuseRealtimeEndpointingDelayMs,
    bool createResponse = true,
    String? voice,
  }) {
    final output = <String, Object?>{
      'format': {'type': 'audio/pcm', 'rate': outputRate},
      if (voice != null && voice.trim().isNotEmpty) 'voice': voice.trim(),
    };
    return {
      'model': model,
      'authorization': {'access_token': apiKey.trim()},
      'session': {
        'instructions': instructions,
        'audio': {
          'input': {
            'format': {'type': 'audio/pcm', 'rate': inputRate},
            'turn_detection': {
              'create_response': createResponse,
              'vad_settings': {
                'type': 'native_vad',
                'endpointing_delay_ms': endpointingDelayMs,
              },
            },
          },
          'output': output,
        },
        'delegation': {'type': 'CLIENT'},
        'delegation_instructions': delegationInstructions,
      },
    };
  }

  static String encodeHandshake({
    required String apiKey,
    required String model,
    required String instructions,
    required String delegationInstructions,
    String? voice,
    int endpointingDelayMs = kMuseRealtimeEndpointingDelayMs,
  }) {
    return jsonEncode(
      handshakeMap(
        apiKey: apiKey,
        model: model,
        instructions: instructions,
        delegationInstructions: delegationInstructions,
        voice: voice,
        endpointingDelayMs: endpointingDelayMs,
      ),
    );
  }

  /// One client event: `{event_id, type, message: {type, ...fields}}`.
  static String encodeClientEvent(
    String type, {
    Map<String, Object?> fields = const <String, Object?>{},
    String? eventId,
  }) {
    return jsonEncode({
      'event_id': eventId ?? newEventId(),
      'type': type,
      'message': {'type': type, ...fields},
    });
  }

  /// `input_audio_buffer.append` with PCM16 bytes base64-encoded.
  static String encodeAudioAppend(Uint8List pcm16, {String? eventId}) {
    return encodeClientEvent(
      'input_audio_buffer.append',
      fields: {'audio': base64Encode(pcm16)},
      eventId: eventId,
    );
  }

  /// The delegation result item (`commentary` / `delegation_output`).
  static String encodeDelegationOutput({
    required String delegationId,
    required String text,
    String? eventId,
  }) {
    return encodeClientEvent(
      'conversation.item.create',
      eventId: eventId,
      fields: {
        'item': {
          'type': 'commentary',
          'role': 'delegation_output',
          'delegation_id': delegationId,
          'content': [
            {'type': 'input_text', 'text': text},
          ],
        },
      },
    );
  }

  /// A developer instruction (context without forcing a reply).
  static String encodeDeveloperInstruction(String text, {String? eventId}) {
    return encodeClientEvent(
      'conversation.item.create',
      eventId: eventId,
      fields: {
        'item': {
          'type': 'instruction',
          'role': 'developer',
          'content': [
            {'type': 'input_text', 'text': text},
          ],
        },
      },
    );
  }

  static String encodeResponseCreate({String? eventId}) =>
      encodeClientEvent('response.create', eventId: eventId);

  static String encodeResponseCancel({String? eventId}) =>
      encodeClientEvent('response.cancel', eventId: eventId);

  /// Decodes one server frame. Returns `null` for anything unrecognized so a
  /// newer server event never breaks the client.
  static MuseRealtimeServerEvent? decodeServerEvent(Object? raw) {
    String text;
    if (raw is String) {
      text = raw;
    } else if (raw is List<int>) {
      text = utf8.decode(raw, allowMalformed: true);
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
    final map = decoded.cast<String, Object?>();
    final messageField = map['message'];
    final message = messageField is Map
        ? messageField.cast<String, Object?>()
        : const <String, Object?>{};
    var type = map['type']?.toString() ?? '';
    if (type.isEmpty) type = message['type']?.toString() ?? '';
    if (type.isEmpty) return null;
    return MuseRealtimeServerEvent(
      type: type,
      message: message,
      eventId: map['event_id']?.toString() ?? '',
    );
  }

  static Uint8List decodeBase64(Object? value) {
    if (value is! String || value.isEmpty) return Uint8List(0);
    try {
      return base64Decode(value);
    } catch (_) {
      return Uint8List(0);
    }
  }
}

/// One decoded server event.
class MuseRealtimeServerEvent {
  const MuseRealtimeServerEvent({
    required this.type,
    required this.message,
    this.eventId = '',
  });

  final String type;
  final Map<String, Object?> message;
  final String eventId;

  String get delegationId => (message['delegation_id'] ?? '').toString();

  String get transcript => (message['transcript'] ?? '').toString();

  String get delta => (message['delta'] ?? '').toString();

  String get status => (message['status'] ?? '').toString();

  Map<String, Object?> get errorObject {
    final error = message['error'];
    if (error is Map) return error.cast<String, Object?>();
    return const <String, Object?>{};
  }

  String get errorMessage =>
      (errorObject['message'] ?? 'Muse Realtime Voice error').toString();

  String get errorParam => (errorObject['param'] ?? '').toString();

  String get errorEventId => (errorObject['event_id'] ?? '').toString();
}

/// Transport seam so tests can drive the client with an in-memory stream
/// pair instead of a real socket.
abstract class MuseRealtimeTransport {
  Stream<dynamic> get incoming;
  void sendText(String text);
  Future<void> close();
}

/// Default transport over `web_socket_channel` (`dart:io`).
class WebSocketMuseRealtimeTransport implements MuseRealtimeTransport {
  WebSocketMuseRealtimeTransport(this._channel);

  final WebSocketChannel _channel;

  @override
  Stream<dynamic> get incoming => _channel.stream;

  @override
  void sendText(String text) => _channel.sink.add(text);

  @override
  Future<void> close() => _channel.sink.close();
}

Future<MuseRealtimeTransport> defaultMuseRealtimeTransport(Uri uri) async {
  final channel = IOWebSocketChannel.connect(
    uri,
    pingInterval: const Duration(seconds: 10),
    connectTimeout: const Duration(seconds: 15),
  );
  await channel.ready;
  return WebSocketMuseRealtimeTransport(channel);
}

/// WebSocket client for Muse Realtime Voice with client-side delegation.
///
/// All failures are surfaced through [errors] or a thrown
/// [MuseRealtimeException] from [connect]; nothing throws across a stream
/// boundary. The API key is only ever written into the handshake frame — it is
/// never logged and never appears in an error message.
class MuseRealtimeClient {
  MuseRealtimeClient({
    Uri? endpoint,
    Future<MuseRealtimeTransport> Function(Uri uri)? transportFactory,
    this.model = kMuseRealtimeModel,
    this.connectTimeout = const Duration(seconds: 15),
    this.maxAttempts = 3,
    this.retryBaseDelay = const Duration(milliseconds: 400),
  }) : endpoint = endpoint ?? Uri.parse(kMuseRealtimeEndpoint),
       _transportFactory = transportFactory ?? defaultMuseRealtimeTransport;

  final Uri endpoint;
  final String model;
  final Duration connectTimeout;

  /// Total attempts for a *connection* failure. A rejected handshake is never
  /// retried (a bad key cannot heal by reconnecting).
  final int maxAttempts;
  final Duration retryBaseDelay;

  final Future<MuseRealtimeTransport> Function(Uri uri) _transportFactory;

  MuseRealtimeTransport? _transport;
  StreamSubscription<dynamic>? _incomingSub;
  Completer<void>? _handshake;
  bool _closing = false;

  MuseRealtimeConnectionState _state = MuseRealtimeConnectionState.idle;
  MuseRealtimeConnectionState get state => _state;

  final StreamController<Uint8List> _audioOut =
      StreamController<Uint8List>.broadcast();
  final StreamController<String> _userDelta = StreamController<String>.broadcast();
  final StreamController<String> _userCompleted =
      StreamController<String>.broadcast();
  final StreamController<String> _assistantDelta =
      StreamController<String>.broadcast();
  final StreamController<void> _interruption = StreamController<void>.broadcast();
  final StreamController<void> _responseCreated =
      StreamController<void>.broadcast();
  final StreamController<void> _responseAudioDone =
      StreamController<void>.broadcast();
  final StreamController<String> _responseDone =
      StreamController<String>.broadcast();
  final StreamController<String> _delegationCreated =
      StreamController<String>.broadcast();
  final StreamController<MuseRealtimeException> _errors =
      StreamController<MuseRealtimeException>.broadcast();

  /// Base64-decoded PCM16 24 kHz reply audio chunks, in arrival order.
  Stream<Uint8List> get audioOut => _audioOut.stream;

  /// `conversation.item.input_audio_transcription.delta` while the user talks.
  Stream<String> get userTranscriptDelta => _userDelta.stream;

  /// `conversation.item.input_audio_transcription.completed` (final text).
  Stream<String> get userTranscriptCompleted => _userCompleted.stream;

  /// `response.output_audio_transcript.delta` (what the model is saying).
  Stream<String> get assistantTranscriptDelta => _assistantDelta.stream;

  /// `input_audio_buffer.speech_started`: the user began talking, including
  /// over a reply. The server already stopped the reply.
  Stream<void> get interruption => _interruption.stream;

  Stream<void> get responseCreated => _responseCreated.stream;

  /// `response.output_audio.done`: the reply's audio is complete.
  Stream<void> get responseAudioDone => _responseAudioDone.stream;

  /// `response.done` with its `status` (`completed`/`cancelled`/…).
  Stream<String> get responseDone => _responseDone.stream;

  /// `conversation.delegation.created` with the opaque `delegation_id`.
  Stream<String> get delegationCreated => _delegationCreated.stream;

  /// Every failure, typed. The session maps these to the overlay error state.
  Stream<MuseRealtimeException> get errors => _errors.stream;

  /// Fires when an ESTABLISHED connection drops (server-initiated close, socket
  /// error, idle drop) so the session can transparently reconnect.
  ///
  /// Never fires for an explicit [close] or for a rejected handshake (the
  /// handshake rejection is a typed error on [errors] / [connect]).
  Stream<MuseRealtimeConnectionState> get connectionLost =>
      _connectionLost.stream;

  final StreamController<MuseRealtimeConnectionState> _connectionLost =
      StreamController<MuseRealtimeConnectionState>.broadcast();

  bool _established = false;

  void _setState(MuseRealtimeConnectionState next) => _state = next;

  /// Opens the socket and completes only after the server's `session.created`.
  ///
  /// Bounded retry with linear backoff on transport failures; a rejected
  /// handshake throws [MuseRealtimeHandshakeException] immediately.
  Future<void> connect({
    required String apiKey,
    required String instructions,
    required String delegationInstructions,
    String? voice,
    int endpointingDelayMs = kMuseRealtimeEndpointingDelayMs,
  }) async {
    if (_state == MuseRealtimeConnectionState.connected) return;
    _closing = false;
    Object? lastError;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      _setState(
        attempt == 1
            ? MuseRealtimeConnectionState.connecting
            : MuseRealtimeConnectionState.reconnecting,
      );
      try {
        await _openOnce(
          apiKey: apiKey,
          instructions: instructions,
          delegationInstructions: delegationInstructions,
          voice: voice,
          endpointingDelayMs: endpointingDelayMs,
        );
        _setState(MuseRealtimeConnectionState.connected);
        _established = true;
        return;
      } on MuseRealtimeHandshakeException catch (error) {
        await _teardown();
        _established = false;
        _setState(MuseRealtimeConnectionState.failed);
        _emitError(error);
        rethrow;
      } catch (error) {
        lastError = error;
        await _teardown();
        if (attempt < maxAttempts) {
          await Future<void>.delayed(retryBaseDelay * attempt);
        }
      }
    }
    _setState(MuseRealtimeConnectionState.failed);
    final error = MuseRealtimeException(
      'Could not connect to Muse Realtime Voice: '
      '${lastError?.runtimeType ?? 'unknown error'}',
    );
    _emitError(error);
    throw error;
  }

  Future<void> _openOnce({
    required String apiKey,
    required String instructions,
    required String delegationInstructions,
    String? voice,
    required int endpointingDelayMs,
  }) async {
    final transport = await _transportFactory(endpoint).timeout(connectTimeout);
    _transport = transport;
    _incomingSub = transport.incoming.listen(
      _handleMessage,
      onError: (Object error, StackTrace stackTrace) {
        _handleTransportFailure(error);
      },
      onDone: _handleTransportDone,
      cancelOnError: false,
    );
    final created = Completer<void>();
    _handshake = created;
    transport.sendText(
      MuseRealtimeCodec.encodeHandshake(
        apiKey: apiKey,
        model: model,
        instructions: instructions,
        delegationInstructions: delegationInstructions,
        voice: voice,
        endpointingDelayMs: endpointingDelayMs,
      ),
    );
    await created.future.timeout(
      connectTimeout,
      onTimeout: () => throw const MuseRealtimeException(
        'Muse Realtime Voice handshake timed out.',
      ),
    );
  }

  void _handleMessage(dynamic raw) {
    final event = MuseRealtimeCodec.decodeServerEvent(raw);
    if (event == null) return;
    final handshake = _handshake;
    if (handshake != null && !handshake.isCompleted) {
      if (event.type == 'session.created') {
        handshake.complete();
        return;
      }
      if (event.type == 'error') {
        handshake.completeError(
          MuseRealtimeHandshakeException(
            event.errorMessage,
            param: event.errorParam.isEmpty ? null : event.errorParam,
          ),
        );
        return;
      }
    }
    switch (event.type) {
      case 'response.output_audio.delta':
        final bytes = MuseRealtimeCodec.decodeBase64(event.message['delta']);
        if (bytes.isNotEmpty && !_audioOut.isClosed) _audioOut.add(bytes);
      case 'input_audio_buffer.speech_started':
        if (!_interruption.isClosed) _interruption.add(null);
      case 'response.created':
        if (!_responseCreated.isClosed) _responseCreated.add(null);
      case 'response.output_audio.done':
        if (!_responseAudioDone.isClosed) _responseAudioDone.add(null);
      case 'response.done':
        if (!_responseDone.isClosed) {
          _responseDone.add(event.status.isEmpty ? 'completed' : event.status);
        }
      case 'conversation.item.input_audio_transcription.delta':
        if (event.delta.isNotEmpty && !_userDelta.isClosed) {
          _userDelta.add(event.delta);
        }
      case 'conversation.item.input_audio_transcription.completed':
        if (!_userCompleted.isClosed) _userCompleted.add(event.transcript);
      case 'response.output_audio_transcript.delta':
        if (event.delta.isNotEmpty && !_assistantDelta.isClosed) {
          _assistantDelta.add(event.delta);
        }
      case 'conversation.delegation.created':
        final id = event.delegationId;
        if (id.isNotEmpty && !_delegationCreated.isClosed) {
          _delegationCreated.add(id);
        }
      case 'error':
        _emitError(
          MuseRealtimeException(
            event.errorMessage,
            serverEventId: event.errorEventId,
          ),
        );
      default:
        // Unrecognized events are ignored on purpose (forward compatibility).
        break;
    }
  }

  void _emitError(MuseRealtimeException error) {
    if (!_errors.isClosed) _errors.add(error);
  }

  void _handleTransportFailure(Object error) {
    if (_closing) return;
    final wasEstablished = _established;
    _established = false;
    _setState(MuseRealtimeConnectionState.failed);
    _emitError(
      MuseRealtimeException(
        'Muse Realtime Voice connection failed: ${error.runtimeType}',
      ),
    );
    if (wasEstablished && !_connectionLost.isClosed) {
      _connectionLost.add(MuseRealtimeConnectionState.failed);
    }
  }

  void _handleTransportDone() {
    if (_closing) return;
    final wasEstablished = _established;
    _established = false;
    _setState(MuseRealtimeConnectionState.closed);
    if (wasEstablished && !_connectionLost.isClosed) {
      _connectionLost.add(MuseRealtimeConnectionState.closed);
    }
  }

  /// Sends one 24 kHz PCM16 frame as `input_audio_buffer.append`.
  void sendAudio(Uint8List pcm16) {
    if (pcm16.isEmpty || _state != MuseRealtimeConnectionState.connected) return;
    _transport?.sendText(MuseRealtimeCodec.encodeAudioAppend(pcm16));
  }

  /// Sends a developer instruction (context without forcing a reply).
  void sendDeveloperInstruction(String text) {
    if (text.trim().isEmpty) return;
    _transport?.sendText(MuseRealtimeCodec.encodeDeveloperInstruction(text));
  }

  /// Sends the delegation result as a `delegation_output` item.
  void sendDelegationOutput({
    required String delegationId,
    required String text,
  }) {
    if (delegationId.isEmpty) return;
    _transport?.sendText(
      MuseRealtimeCodec.encodeDelegationOutput(
        delegationId: delegationId,
        text: text,
      ),
    );
  }

  void sendResponseCreate() {
    _transport?.sendText(MuseRealtimeCodec.encodeResponseCreate());
  }

  void sendCancel() {
    _transport?.sendText(MuseRealtimeCodec.encodeResponseCancel());
  }

  Future<void> _teardown() async {
    final sub = _incomingSub;
    _incomingSub = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {
        // Best effort.
      }
    }
    final transport = _transport;
    _transport = null;
    if (transport != null) {
      try {
        await transport.close();
      } catch (_) {
        // Best effort.
      }
    }
    final handshake = _handshake;
    _handshake = null;
    if (handshake != null && !handshake.isCompleted) {
      handshake.completeError(
        const MuseRealtimeException('Muse Realtime Voice connection closed.'),
      );
      // The caller already observes the thrown error; never let this future
      // surface as an unhandled async error.
      handshake.future.ignore();
    }
  }

  Future<void> close() async {
    _closing = true;
    _established = false;
    await _teardown();
    _setState(MuseRealtimeConnectionState.closed);
  }

  Future<void> dispose() async {
    await close();
    await _audioOut.close();
    await _userDelta.close();
    await _userCompleted.close();
    await _assistantDelta.close();
    await _interruption.close();
    await _responseCreated.close();
    await _responseAudioDone.close();
    await _responseDone.close();
    await _delegationCreated.close();
    await _connectionLost.close();
    await _errors.close();
  }
}
