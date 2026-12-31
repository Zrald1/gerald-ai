import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'assemblyai_stt_client.dart';
import 'pcm_chunker.dart';
import 'stt_client.dart';
import 'tinyasr_event_mapper.dart';
import 'tinyasr_model_store.dart';

/// Thin injectable boundary over `gerald_tinyasr_bridge.dll` (or a test fake).
///
/// Every method maps 1:1 onto one `extern "C"` symbol from
/// `tools/tinyasr_bridge/src/lib.rs`; the real implementation lives in
/// [FfiTinyAsrBridge]. Tests inject fakes so no DLL is loaded.
abstract class TinyAsrBridge {
  /// `gerald_tinyasr_abi_version()`: `(bridgeAbi << 16) | tinyasrVersion`.
  int abiVersion();

  /// Loads the `.tzf` + `silero_vad.onnx` model files; returns an opaque handle
  /// (0 on failure, reason available via [lastError]).
  int loadModels(String asrPath, String vadPath);

  /// Frees a models handle. Safe on 0.
  void freeModels(int models);

  /// `gerald_tinyasr_chunk_ms(models)` (streaming chunk in ms).
  int chunkMs(int models);

  /// The model's language codes (`gerald_tinyasr_langs_json`).
  List<String> languages(int models);

  /// Creates a streaming session in exactly one language (`0` on failure).
  int sessionNew(int models, String language, {int beam, int lowCpu});

  /// Pushes mono 16 kHz PCM16 LE bytes; returns the raw JSON event array
  /// (empty when there is nothing to report).
  String sessionPushPcm16(int session, Uint8List bytes, int sampleRate);

  /// Finishes the session; returns the final JSON event array.
  String sessionFinish(int session);

  /// Frees a session handle. Safe on 0.
  void sessionFree(int session);

  /// Loads `tinylid.bin` (+ optional VAD); returns an opaque handle (0 on
  /// failure).
  int loadLid(String lidPath, String vadPath);

  /// Frees a `tinylid` handle. Safe on 0.
  void freeLid(int lid);

  /// Runs `tinylid` over mono 16 kHz PCM16 LE audio restricted to
  /// [candidates]; returns a [TinyAsrLidResult].
  TinyAsrLidResult detectLid(int lid, Uint8List pcm16, String candidates);

  /// Last bridge-level error message (empty when none).
  String lastError();
}

/// Result of one `tinylid_detect_pcm16` call.
class TinyAsrLidResult {
  const TinyAsrLidResult({
    required this.code,
    this.language = '',
    this.probability = 0,
  });

  /// `1` found, `0` no speech / no known candidate, `-1` bad arguments.
  final int code;

  /// Chosen language code when [code] == 1.
  final String language;

  /// Detection probability (`p_out`).
  final double probability;

  bool get found => code == 1 && language.trim().isNotEmpty;
}

/// Real `dart:ffi` binding for `gerald_tinyasr_bridge.dll`.
///
/// Resolves the DLL from `GERALD_TINYASR_DLL`, then next to the executable
/// (`<exe dir>\gerald_tinyasr_bridge.dll`, then
/// `<exe dir>\data\tinyasr\gerald_tinyasr_bridge.dll`). All strings returned
/// by the bridge are owned copies; they are freed here via
/// `gerald_tinyasr_free_string`.
class FfiTinyAsrBridge implements TinyAsrBridge {
  FfiTinyAsrBridge._(this._lib, this.path);

  static const String dllEnvVar = 'GERALD_TINYASR_DLL';
  static const String dllName = 'gerald_tinyasr_bridge.dll';

  /// Opens the bridge once per path. Cached so repeated sessions do not
  /// re-open the DLL; a test that sets [dllEnvVar] gets the overridden path.
  static FfiTinyAsrBridge open({
    Map<String, String>? environment,
    String? resolvedExecutable,
  }) {
    final path = resolveDllPath(
      environment: environment,
      resolvedExecutable: resolvedExecutable,
    );
    return FfiTinyAsrBridge._(DynamicLibrary.open(path), path);
  }

  final DynamicLibrary _lib;
  final String path;

  late final _abiVersion = _lib.lookupFunction<Uint32 Function(), int Function()>(
    'gerald_tinyasr_abi_version',
  );
  late final _loadModels = _lib.lookupFunction<
    Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Size),
    Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, int)
  >('gerald_tinyasr_models_load');
  late final _freeModels = _lib.lookupFunction<
    Void Function(Pointer<Void>),
    void Function(Pointer<Void>)
  >('gerald_tinyasr_models_free');
  late final _chunkMs = _lib.lookupFunction<
    Uint32 Function(Pointer<Void>),
    int Function(Pointer<Void>)
  >('gerald_tinyasr_chunk_ms');
  late final _langsJson = _lib.lookupFunction<
    Int32 Function(Pointer<Void>, Pointer<Utf8>, Size),
    int Function(Pointer<Void>, Pointer<Utf8>, int)
  >('gerald_tinyasr_langs_json');
  late final _sessionNew = _lib.lookupFunction<
    Pointer<Void> Function(
      Pointer<Void>,
      Pointer<Utf8>,
      Uint32,
      Int32,
      Pointer<Utf8>,
      Size,
    ),
    Pointer<Void> Function(
      Pointer<Void>,
      Pointer<Utf8>,
      int,
      int,
      Pointer<Utf8>,
      int,
    )
  >('gerald_tinyasr_session_new');
  late final _sessionPush = _lib.lookupFunction<
    Pointer<Utf8> Function(Pointer<Void>, Pointer<Uint8>, Size, Uint32),
    Pointer<Utf8> Function(Pointer<Void>, Pointer<Uint8>, int, int)
  >('gerald_tinyasr_session_push_pcm16');
  late final _sessionFinish = _lib.lookupFunction<
    Pointer<Utf8> Function(Pointer<Void>),
    Pointer<Utf8> Function(Pointer<Void>)
  >('gerald_tinyasr_session_finish');
  late final _sessionFree = _lib.lookupFunction<
    Void Function(Pointer<Void>),
    void Function(Pointer<Void>)
  >('gerald_tinyasr_session_free');
  late final _lidLoad = _lib.lookupFunction<
    Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Size),
    Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, int)
  >('gerald_tinylid_load');
  late final _lidFree = _lib.lookupFunction<
    Void Function(Pointer<Void>),
    void Function(Pointer<Void>)
  >('gerald_tinylid_free');
  late final _lidDetect = _lib.lookupFunction<
    Int32 Function(
      Pointer<Void>,
      Pointer<Uint8>,
      Size,
      Uint32,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Size,
      Pointer<Float>,
    ),
    int Function(
      Pointer<Void>,
      Pointer<Uint8>,
      int,
      int,
      Pointer<Utf8>,
      Pointer<Utf8>,
      int,
      Pointer<Float>,
    )
  >('gerald_tinylid_detect_pcm16');
  late final _freeString = _lib.lookupFunction<
    Void Function(Pointer<Utf8>),
    void Function(Pointer<Utf8>)
  >('gerald_tinyasr_free_string');
  late final _lastError = _lib.lookupFunction<
    Pointer<Utf8> Function(),
    Pointer<Utf8> Function()
  >('gerald_tinyasr_last_error');

  static const int _errLen = 512;

  @override
  int abiVersion() => _abiVersion();

  @override
  int loadModels(String asrPath, String vadPath) {
    final asr = asrPath.toNativeUtf8();
    final vad = vadPath.toNativeUtf8();
    final err = calloc<Uint8>(_errLen).cast<Utf8>();
    try {
      final handle = _loadModels(asr, vad, err, _errLen);
      return handle.address;
    } finally {
      calloc.free(asr);
      calloc.free(vad);
      calloc.free(err);
    }
  }

  @override
  void freeModels(int models) {
    if (models == 0) return;
    _freeModels(Pointer<Void>.fromAddress(models));
  }

  @override
  int chunkMs(int models) => _chunkMs(Pointer<Void>.fromAddress(models));

  @override
  List<String> languages(int models) {
    if (models == 0) return const [];
    final out = calloc<Uint8>(1024).cast<Utf8>();
    try {
      final written = _langsJson(Pointer<Void>.fromAddress(models), out, 1024);
      if (written < 0) return const [];
      final text = out.toDartString();
      final decoded = _decodeStringList(text);
      return decoded;
    } finally {
      calloc.free(out);
    }
  }

  static List<String> _decodeStringList(String text) {
    try {
      final decoded = _jsonDecode(text);
      if (decoded is List) {
        return [
          for (final item in decoded)
            if (item is String && item.trim().isNotEmpty) item.trim(),
        ];
      }
    } catch (_) {
      // Treated as no languages.
    }
    return const [];
  }

  @override
  int sessionNew(int models, String language, {int beam = 0, int lowCpu = 0}) {
    final lang = language.toNativeUtf8();
    final err = calloc<Uint8>(_errLen).cast<Utf8>();
    try {
      final handle = _sessionNew(
        Pointer<Void>.fromAddress(models),
        lang,
        beam,
        lowCpu,
        err,
        _errLen,
      );
      return handle.address;
    } finally {
      calloc.free(lang);
      calloc.free(err);
    }
  }

  @override
  String sessionPushPcm16(int session, Uint8List bytes, int sampleRate) {
    if (session == 0 || bytes.isEmpty) return '';
    final native = calloc<Uint8>(bytes.length);
    try {
      native.asTypedList(bytes.length).setAll(0, bytes);
      final ptr = _sessionPush(
        Pointer<Void>.fromAddress(session),
        native,
        bytes.length,
        sampleRate,
      );
      return _takeString(ptr);
    } finally {
      calloc.free(native);
    }
  }

  @override
  String sessionFinish(int session) {
    if (session == 0) return '';
    final ptr = _sessionFinish(Pointer<Void>.fromAddress(session));
    return _takeString(ptr);
  }

  @override
  void sessionFree(int session) {
    if (session == 0) return;
    _sessionFree(Pointer<Void>.fromAddress(session));
  }

  @override
  int loadLid(String lidPath, String vadPath) {
    final lid = lidPath.toNativeUtf8();
    final vad = vadPath.toNativeUtf8();
    final err = calloc<Uint8>(_errLen).cast<Utf8>();
    try {
      final handle = _lidLoad(lid, vad, err, _errLen);
      return handle.address;
    } finally {
      calloc.free(lid);
      calloc.free(vad);
      calloc.free(err);
    }
  }

  @override
  void freeLid(int lid) {
    if (lid == 0) return;
    _lidFree(Pointer<Void>.fromAddress(lid));
  }

  @override
  TinyAsrLidResult detectLid(int lid, Uint8List pcm16, String candidates) {
    if (lid == 0 || pcm16.isEmpty) {
      return const TinyAsrLidResult(code: -1);
    }
    final native = calloc<Uint8>(pcm16.length);
    final cand = candidates.toNativeUtf8();
    final langOut = calloc<Uint8>(32).cast<Utf8>();
    final pOut = calloc<Float>();
    try {
      native.asTypedList(pcm16.length).setAll(0, pcm16);
      final rc = _lidDetect(
        Pointer<Void>.fromAddress(lid),
        native,
        pcm16.length,
        PcmChunker.sampleRate,
        cand,
        langOut,
        32,
        pOut,
      );
      return TinyAsrLidResult(
        code: rc,
        language: rc == 1 ? langOut.toDartString() : '',
        probability: rc == 1 ? pOut.value : 0,
      );
    } finally {
      calloc.free(native);
      calloc.free(cand);
      calloc.free(langOut);
      calloc.free(pOut);
    }
  }

  @override
  String lastError() {
    final ptr = _lastError();
    if (ptr == nullptr) return '';
    return ptr.toDartString();
  }

  /// Copies a bridge-owned string immediately and frees it via the bridge.
  String _takeString(Pointer<Utf8> ptr) {
    if (ptr == nullptr) return '';
    try {
      return ptr.toDartString();
    } finally {
      _freeString(ptr);
    }
  }

  /// Resolves the bridge DLL path. Order: `GERALD_TINYASR_DLL` → next to the
  /// executable → `<exe dir>/data/tinyasr/<dll>` → the bare DLL name (lets the
  /// OS search PATH).
  static String resolveDllPath({
    Map<String, String>? environment,
    String? resolvedExecutable,
  }) {
    final env = environment ?? Platform.environment;
    final override = env[dllEnvVar]?.trim() ?? '';
    if (override.isNotEmpty) return override;
    final exe = resolvedExecutable ?? Platform.resolvedExecutable;
    final exeDir = File(exe).parent.path;
    final beside = '$exeDir${Platform.pathSeparator}$dllName';
    if (File(beside).existsSync()) return beside;
    final nested =
        '$exeDir${Platform.pathSeparator}data${Platform.pathSeparator}tinyasr${Platform.pathSeparator}$dllName';
    if (File(nested).existsSync()) return nested;
    return dllName;
  }
}

Object? _jsonDecode(String text) => jsonDecode(text);

/// How much buffered audio `auto` mode waits for before running `tinylid`,
/// and how often it retries while there is still not enough speech.
class TinyAsrAutoLanguageConfig {
  const TinyAsrAutoLanguageConfig({
    this.minBuffer = const Duration(milliseconds: 1500),
    this.maxBuffer = const Duration(seconds: 3),
    this.retryEvery = const Duration(milliseconds: 500),
    this.fallbackLanguage = 'en',
  });

  /// Minimum audio before the first `tinylid` attempt.
  final Duration minBuffer;

  /// Hard cap: after this much audio the session starts with [fallbackLanguage]
  /// even if `tinylid` never returns a language.
  final Duration maxBuffer;

  /// Interval between `tinylid` retries while waiting.
  final Duration retryEvery;

  /// Language used when detection fails or nothing is detected.
  final String fallbackLanguage;
}

/// Local TinyASR speech-to-text provider (optional alternative to AssemblyAI).
///
/// Implements [LanguageSttClient]: the controller passes the configured
/// language (`auto` or a fixed code). A fixed language skips language
/// detection entirely. `auto` buffers PCM16 until there is enough audio, runs
/// `tinylid` against the pack's languages, and replays the buffered audio into
/// the session created for the chosen language (falling back to English).
///
/// All native failures become `AssemblySttEvent(type: 'Error', ...)` events on
/// the session stream; `sendAudio` never throws after a session exists.
class TinyAsrSttClient implements LanguageSttClient {
  TinyAsrSttClient({
    TinyAsrModelInstaller? installer,
    TinyAsrBridge? bridge,
    this.modelPack = 'en-es-it-pt',
    this.autoLanguage = const TinyAsrAutoLanguageConfig(),
  }) : _installer = installer ?? FlutterTinyAsrModelInstaller(),
       _bridge = bridge;


  final TinyAsrModelInstaller _installer;

  /// Injected bridge; when null the real FFI bridge is opened lazily.
  TinyAsrBridge? _bridge;

  /// Model pack name (from settings).
  final String modelPack;

  /// Auto-language buffering knobs.
  final TinyAsrAutoLanguageConfig autoLanguage;

  /// Opens (or returns the injected) bridge.
  TinyAsrBridge _ensureBridge() {
    final existing = _bridge;
    if (existing != null) return existing;
    return _bridge = FfiTinyAsrBridge.open();
  }

  @override
  Future<AssemblySttSession> connect({
    required String apiKey,
    String language = 'auto',
  }) async {
    final bridge = _ensureBridge();
    // ABI check: low 16 bits are tinyasr_version (the model format), high 16
    // the bridge ABI. A mismatch is a plain rebuild/reinstall error.
    final abi = bridge.abiVersion();
    if (abi == 0) {
      throw StateError(
        'TinyASR bridge did not report an ABI version. Reinstall Gerald.',
      );
    }
    if ((abi & 0xFFFF) != 10) {
      throw StateError(
        'TinyASR model format v${abi & 0xFFFF} is not supported (expected v10). '
        'Reinstall Gerald.',
      );
    }

    final paths = await _installer.ensureInstalled(modelPack);
    final models = bridge.loadModels(paths.model, paths.vad);
    if (models == 0) {
      final reason = bridge.lastError();
      throw StateError(
        reason.isEmpty
            ? 'Could not load the TinyASR model.'
            : 'Could not load the TinyASR model: $reason',
      );
    }
    final packLanguages = bridge.languages(models);
    final languages = packLanguages.isEmpty ? paths.languages : packLanguages;

    return _TinyAsrSttSession(
      bridge: bridge,
      models: models,
      lidPath: paths.lid,
      vadPath: paths.vad,
      packLanguages: languages,
      configuredLanguage: language,
      autoLanguage: autoLanguage,
    );
  }
}

class _TinyAsrSttSession implements AssemblySttSession {
  _TinyAsrSttSession({
    required TinyAsrBridge bridge,
    required int models,
    required this.lidPath,
    required this.vadPath,
    required this.packLanguages,
    required String configuredLanguage,
    required this.autoLanguage,
  }) : _bridge = bridge,
       _models = models,
       _configuredLanguage = configuredLanguage.trim().toLowerCase() {
    // A fixed language needs no tinylid: create the native session right away
    // so the caller can push audio immediately.
    if (_configuredLanguage != 'auto' && _configuredLanguage.isNotEmpty) {
      _startSession(_configuredLanguage);
    }
  }

  final TinyAsrBridge _bridge;
  final int _models;
  final String lidPath;
  final String vadPath;
  final List<String> packLanguages;
  final String _configuredLanguage;
  final TinyAsrAutoLanguageConfig autoLanguage;

  final StreamController<AssemblySttEvent> _events =
      StreamController<AssemblySttEvent>.broadcast();
  final TinyAsrEventMapper _mapper = TinyAsrEventMapper();

  /// Live session handle; 0 until the language is resolved (auto mode).
  int _session = 0;
  int _lid = 0;
  bool _lidLoaded = false;

  /// Whether the session's language is resolved and pushes can happen.
  bool _started = false;

  /// The language the session was created with.
  String _language = '';

  /// PCM16 buffered in `auto` mode before the session exists.
  final BytesBuilder _pending = BytesBuilder(copy: false);
  int _pendingBytes = 0;

  /// Set once `tinylid` ran at least once, so retries are throttled by
  /// [TinyAsrAutoLanguageConfig.retryEvery] instead of delaying the first try.
  bool _lidAttempted = false;
  final Stopwatch _retryClock = Stopwatch()..start();

  bool _finished = false;
  bool _terminated = false;
  bool _errorReported = false;

  @override
  Stream<AssemblySttEvent> get events => _events.stream;

  /// The language the session ended up recognizing in (empty before start).
  String get language => _language;

  /// Bytes currently buffered in `auto` mode awaiting language detection.
  int get bufferedBytes => _pendingBytes;

  @override
  void sendAudio(Uint8List bytes) {
    if (_terminated || _finished || bytes.isEmpty) return;
    if (_started) {
      _push(bytes);
      return;
    }
    // Auto language mode: accumulate until there is enough audio to run
    // tinylid, then create the session and replay everything buffered.
    _pending.add(bytes);
    _pendingBytes += bytes.length;
    if (_pendingBytes < _bytesFor(autoLanguage.minBuffer)) return;
    if (_lidAttempted &&
        _pendingBytes < _bytesFor(autoLanguage.maxBuffer) &&
        _retryClock.elapsed < autoLanguage.retryEvery) {
      return;
    }
    _retryClock
      ..reset()
      ..start();
    _resolveAndStart();
  }

  /// PCM16 byte count for [duration] at the fixed 16 kHz mono capture rate.
  static int _bytesFor(Duration duration) {
    final bytes =
        duration.inMicroseconds *
        PcmChunker.sampleRate *
        PcmChunker.bytesPerSample ~/
        1000000;
    return bytes < 1 ? 1 : bytes;
  }

  /// Runs `tinylid` over everything buffered so far; starts the session in the
  /// detected (or fallback) language and replays the buffered audio.
  void _resolveAndStart() {
    var chosen = '';
    final buffer = _pending.toBytes();
    if (_configuredLanguage != 'auto') {
      chosen = _configuredLanguage;
    } else {
      chosen = _detectLanguage(buffer);
    }
    if (!_startSession(chosen)) return;
    _pending.clear();
    _pendingBytes = 0;
    if (buffer.isNotEmpty) _push(buffer);
  }

  String _detectLanguage(Uint8List buffer) {
    _lidAttempted = true;
    if (packLanguages.isEmpty) return autoLanguage.fallbackLanguage;
    if (!_lidLoaded) {
      _lid = _bridge.loadLid(lidPath, vadPath);
      _lidLoaded = true;
    }
    if (_lid == 0) return autoLanguage.fallbackLanguage;
    final result = _bridge.detectLid(
      _lid,
      buffer,
      packLanguages.join(','),
    );
    if (result.found && packLanguages.contains(result.language)) {
      return result.language;
    }
    return autoLanguage.fallbackLanguage;
  }

  bool _startSession(String language) {
    var target = language.trim().toLowerCase();
    if (target.isEmpty || target == 'auto') {
      target = autoLanguage.fallbackLanguage;
    }
    final session = _bridge.sessionNew(_models, target, beam: 0, lowCpu: 0);
    if (session == 0) {
      var reason = _bridge.lastError();
      if (reason.isEmpty) reason = 'Could not start TinyASR session for "$target".';
      // A fixed language the pack lacks: fall back to English like auto does.
      if (target != autoLanguage.fallbackLanguage &&
          packLanguages.isNotEmpty &&
          !packLanguages.contains(target)) {
        final fallback = _bridge.sessionNew(
          _models,
          autoLanguage.fallbackLanguage,
          beam: 0,
          lowCpu: 0,
        );
        if (fallback != 0) {
          _session = fallback;
          _language = autoLanguage.fallbackLanguage;
          _started = true;
          return true;
        }
      }
      _fail(reason);
      return false;
    }
    _session = session;
    _language = target;
    _started = true;
    return true;
  }

  void _push(Uint8List bytes) {
    if (_session == 0) return;
    final json = _bridge.sessionPushPcm16(_session, bytes, PcmChunker.sampleRate);
    if (json.isEmpty) {
      _reportIfBridgeError();
      return;
    }
    _emit(_mapper.mapJsonArray(json));
  }

  @override
  Future<void> forceEndpoint() async {
    if (_terminated || _finished) return;
    _finished = true;
    // Resolve a pending auto-language session with what we have so the
    // buffered audio is still transcribed.
    if (!_started) {
      if (_pendingBytes > 0) {
        _resolveAndStart();
      } else {
        _terminated = true;
        _closeAfterError();
        return;
      }
    }
    if (_session != 0) {
      final json = _bridge.sessionFinish(_session);
      if (json.isNotEmpty) _emit(_mapper.mapJsonArray(json));
    }
    _emit(_mapper.finish());
    // Release the native session as soon as the transcript is complete so the
    // controller's `terminate()` stays an idempotent no-op.
    _release();
  }

  @override
  Future<void> terminate() async {
    if (_terminated) return;
    _terminated = true;
    _release();
    if (!_events.isClosed) await _events.close();
  }

  void _release() {
    if (_session != 0) {
      _bridge.sessionFree(_session);
      _session = 0;
    }
    if (_lidLoaded && _lid != 0) {
      _bridge.freeLid(_lid);
      _lid = 0;
    }
    _lidLoaded = false;
    _pending.clear();
    _pendingBytes = 0;
  }

  /// Emits an `Error` event once and closes the stream without throwing.
  void _fail(String message) {
    if (_errorReported || _terminated) return;
    _errorReported = true;
    _finished = true;
    if (!_events.isClosed) {
      _events.add(
        AssemblySttEvent(
          type: 'Error',
          error: message.isEmpty ? 'TinyASR transcription failed.' : message,
        ),
      );
    }
  }

  void _reportIfBridgeError() {
    final reason = _bridge.lastError();
    if (reason.isNotEmpty) _fail(reason);
  }

  void _emit(List<AssemblySttEvent> events) {
    if (events.isEmpty || _events.isClosed) return;
    for (final event in events) {
      _events.add(event);
    }
  }

  void _closeAfterError() {
    _release();
    if (!_events.isClosed) unawaited(_events.close());
  }
}

