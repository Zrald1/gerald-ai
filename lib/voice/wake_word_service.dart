import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode, kProfileMode;
import 'package:flutter/services.dart' show ByteData, rootBundle;
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import 'package:record/record.dart' show InputDevice;

import 'capture_volume_guard.dart';
import 'microphone_capture_service.dart';
import 'pcm_chunker.dart';
import 'wake_listener_failure.dart';
import 'wakekit_onnx_shape.dart';
import 'wakekit_pipeline.dart';
import 'wakeword_manifest.dart';

export 'wakeword_manifest.dart'
    show
        WakeWordModel,
        WakeWordModelEval,
        effectiveWakeThreshold,
        findWakeWordModel,
        normalizeWakeModelId,
        normalizeWakeWordLabel,
        parseWakeWordManifest;

/// Resolves whether wake-listener diagnostics are logged.
///
/// On by default in debug/profile builds so a live `flutter run` proves the
/// whole path (state transitions, mic chunks, amplitude, keyword results) and
/// off in release. Override with `--dart-define=GERALD_WAKE_DIAGNOSTICS=1`
/// (or `0`/`false`/`no`/`off` to silence it).
bool resolveWakeDiagnostics() {
  const raw = String.fromEnvironment('GERALD_WAKE_DIAGNOSTICS');
  final value = raw.trim().toLowerCase();
  if (value == '1' || value == 'true' || value == 'yes' || value == 'on') {
    return true;
  }
  if (value == '0' || value == 'false' || value == 'no' || value == 'off') {
    return false;
  }
  return kDebugMode || kProfileMode;
}

/// Cached gate for wake diagnostics; see [resolveWakeDiagnostics].
final bool _wakeDiagnostics = resolveWakeDiagnostics();

/// How many decoded audio chunks (50 ms each) between diagnostic log lines.
const int diagnosticsChunkInterval = 40;

/// Whether a wake-listener open performed inside a controller retry round is
/// watched for a dead (digitally silent) stream.
///
/// Windows can hand a shared-mode capture stream to an app while a call app
/// still owns the endpoint (its own AEC/DSP, or an exclusive holder that only
/// half-releases); the open then succeeds but no audio ever arrives, which to
/// the user is indistinguishable from the original "wake word dies in a call"
/// bug. A real microphone never reports an exact digital zero for seconds, so
/// `_peakSample == 0` over the whole window is a strong signal and produces
/// zero false positives on a genuinely quiet room.
///
/// One line to disable it if field reports ever show false positives.
const bool kDetectSilentWakeStream = true;

/// How long a retry-round open must deliver audio before the stream is
/// declared dead. Measured against the service's injected clock.
const Duration kSilentWakeStreamWindow = Duration(seconds: 3);

/// Lifetime state of the always-on keyword listener.
enum WakeListenerState {
  /// Not started (disabled, stopped, or never started).
  off,

  /// Model files are being extracted/loaded and the microphone is opening.
  starting,

  /// The microphone is open and audio is being decoded for keywords.
  listening,

  /// Intentionally paused (e.g. while the voice path owns the microphone).
  suspended,

  /// Startup or runtime failure; see `lastError`.
  failed,
}

/// Bundled-file layout and tuning for the Wakekit ONNX wake-word listener.
///
/// The defaults point at the models bundled under `assets/wakeword/` and
/// mirrored to `%LOCALAPPDATA%\Gerald\wakeword\<version>` at runtime (ONNX
/// Runtime sessions open real file paths, not Flutter assets).
class WakeWordConfig {
  const WakeWordConfig({
    this.modelId = defaultModelId,
    this.assetVersion = defaultAssetVersion,
    this.manifestAsset = defaultManifestAsset,
    this.melFile = defaultMelFile,
    this.embeddingFile = defaultEmbeddingFile,
    this.threshold = defaultThreshold,
    this.sampleRate = PcmChunker.sampleRate,
    this.minDetectionGap = defaultMinDetectionGap,
  });

  /// Bumped whenever a bundled model or the manifest changes so an app update
  /// re-extracts instead of reusing stale files.
  static const String defaultAssetVersion = 'wakekit-gerald-v1';

  /// Wake phrase model id (`gerald` or `hey_gerald`); resolved against the
  /// manifest, never a filename.
  static const String defaultModelId = 'gerald';

  static const String defaultManifestAsset = 'assets/wakeword/manifest.json';

  /// Asset directory holding the manifest, the two frozen shared models and
  /// one trained head per phrase.
  static const String defaultAssetDir = 'assets/wakeword';

  static const String defaultMelFile = 'melspectrogram.onnx';
  static const String defaultEmbeddingFile = 'embedding_model.onnx';

  /// Persisted wake sensitivity default, centred at 0.25 (see
  /// [effectiveWakeThreshold]); never a raw Wakekit score. Mirrors
  /// `VoiceSettings.defaultWakeThreshold` (0.15): real speech scores 0.94-0.97
  /// on these heads while media bleed reaches 0.70-0.80, so 0.15 keeps the
  /// effective threshold above the bleed band.
  static const double defaultThreshold = 0.15;
  static const Duration defaultMinDetectionGap = Duration(seconds: 2);

  /// Versioned sub-directory under the writable wake-word root.
  final String assetVersion;

  /// Model id selected in the settings panel.
  final String modelId;

  /// Asset path of the Wakekit manifest (the source of truth for the head
  /// filename and its measured threshold).
  final String manifestAsset;

  /// Frozen shared feature-extractor model filename.
  final String melFile;

  /// Frozen shared embedding model filename.
  final String embeddingFile;

  /// Wake sensitivity (clamped to 0.05..0.9); mapped onto the manifest
  /// threshold by [effectiveWakeThreshold].
  final double threshold;

  /// Sample rate for both feature extraction and waveform acceptance.
  final int sampleRate;

  /// Minimum time between emitted detections (de-dupes buffered audio).
  final Duration minDetectionGap;

  /// Returns a copy with [modelId] normalized and [threshold] clamped.
  WakeWordConfig normalized() {
    final clamped = threshold.isNaN
        ? defaultThreshold
        : threshold.clamp(0.05, 0.9).toDouble();
    final id = normalizeWakeModelId(modelId);
    if (clamped == threshold && id == modelId) return this;
    return copyWith(modelId: id, threshold: clamped);
  }

  WakeWordConfig copyWith({
    String? modelId,
    double? threshold,
    Duration? minDetectionGap,
  }) {
    return WakeWordConfig(
      assetVersion: assetVersion,
      modelId: modelId ?? this.modelId,
      manifestAsset: manifestAsset,
      melFile: melFile,
      embeddingFile: embeddingFile,
      threshold: threshold ?? this.threshold,
      sampleRate: sampleRate,
      minDetectionGap: minDetectionGap ?? this.minDetectionGap,
    );
  }

  /// Asset path for a bundled wake-word file, e.g.
  /// `assets/wakeword/melspectrogram.onnx`.
  String assetPath(String name) => '$defaultAssetDir/$name';
}

/// Converts little-endian PCM16 bytes into normalized `[-1, 1]` samples.
///
/// `record`'s stream chunks are usually even (1600-byte 50 ms frames), but an
/// odd trailing byte carries over into the next call so a sample boundary is
/// never dropped and the remaining samples never desynchronize.
Float32List pcm16ToFloat32(Uint8List bytes) {
  final converter = Pcm16ToFloat32();
  return converter.convert(bytes);
}

/// Stateful PCM16 → Float32 converter; see [pcm16ToFloat32].
class Pcm16ToFloat32 {
  int? _carry;

  /// Converts [bytes] (little-endian signed 16-bit PCM) to samples -1..1.
  /// A trailing odd byte is retained and prefixed to the next call.
  Float32List convert(Uint8List bytes) {
    if (bytes.isEmpty) return Float32List(0);
    final Uint8List data;
    final pending = _carry;
    if (pending != null && bytes.isNotEmpty) {
      final merged = Uint8List(bytes.length + 1);
      merged[0] = pending;
      merged.setRange(1, merged.length, bytes);
      data = merged;
    } else {
      data = bytes;
    }
    _carry = null;
    final sampleCount = data.length ~/ PcmChunker.bytesPerSample;
    final samples = Float32List(sampleCount);
    final view = ByteData.sublistView(data);
    for (var i = 0; i < sampleCount; i++) {
      samples[i] =
          view.getInt16(i * PcmChunker.bytesPerSample, Endian.little) / 32768.0;
    }
    if (data.length.isOdd) _carry = data.last;
    return samples;
  }

  /// Drops any carried byte (call between capture sessions).
  void reset() {
    _carry = null;
  }
}

/// One detected wake-word label as emitted by the keyword spotter.
class WakeWordDetection {
  const WakeWordDetection(this.label, {this.raw = ''});

  /// Normalized label: lowercase, `@` stripped, spaces → underscores.
  final String label;

  /// Exact string the spotter returned (the resolved model id).
  final String raw;
}

/// Boundary around the wake-word spotter so tests (and the service's
/// lifecycle) never touch `package:flutter_onnxruntime` directly.
abstract class KeywordSpotterAdapter {
  /// Loads native bindings; called once before [createSpotter].
  Future<void> initialize();

  /// Creates the mel/embedding/head sessions from extracted [assets].
  Future<void> createSpotter(WakeWordConfig config, WakeWordAssets assets);

  /// Feeds one block of 16 kHz mono float samples into the spotter.
  Future<void> acceptWaveform(Float32List samples, int sampleRate);

  /// Returns the pending hit label once (empty string when nothing fired).
  Future<String> pollKeyword();

  /// Clears only the pending hit; feature buffers stay warm.
  Future<void> reset();

  /// Drops buffered audio/features so the next stream starts fresh.
  Future<void> resetStream();

  /// The model id the loaded head belongs to, or empty when nothing loaded.
  String get loadedModelId;

  /// Whether the last feed failed and the spotter must be recreated.
  bool get failed;

  /// Last adapter/pipeline failure, or `null` when healthy.
  Object? get lastError;

  /// Highest head score seen since the last call (diagnostics only).
  double takePeakScore();

  /// Frees the sessions. Safe to call more than once.
  Future<void> destroy();
}

/// Extracted (writable) file paths for one Wakekit install.
class WakeWordAssets {
  const WakeWordAssets({
    required this.manifest,
    required this.mel,
    required this.embedding,
    required this.head,
    required this.model,
  });

  final String manifest;
  final String mel;
  final String embedding;
  final String head;

  /// Manifest entry the selected head was resolved from.
  final WakeWordModel model;

  String get modelId => model.id;
}

/// Extracts the bundled wake-word assets to a runtime-readable directory.
abstract class WakeWordAssetInstaller {
  /// Returns the writable file paths for [config], copying assets if needed.
  Future<WakeWordAssets> ensureInstalled(WakeWordConfig config);
}

/// Installs `assets/wakeword/...` into the app-data wake-word directory.
///
/// Target root is `%LOCALAPPDATA%\Gerald\wakeword` (falling back to the system
/// temp dir), overridable with `GERALD_WAKE_WORD_DIR`; the versioned config
/// directory is `<root>\<assetVersion>`.
class FlutterWakeWordAssetInstaller implements WakeWordAssetInstaller {
  FlutterWakeWordAssetInstaller({
    Map<String, String>? environment,
    Directory? rootOverride,
    Future<ByteData> Function(String key)? assetLoader,
  }) : _environment = environment,
       _rootOverride = rootOverride,
       _assetLoader = assetLoader ?? rootBundle.load;

  final Map<String, String>? _environment;
  final Directory? _rootOverride;
  final Future<ByteData> Function(String key) _assetLoader;

  Directory resolveRoot() {
    if (_rootOverride != null) return _rootOverride;
    final env = _environment ?? Platform.environment;
    final override = env['GERALD_WAKE_WORD_DIR']?.trim() ?? '';
    if (override.isNotEmpty) return Directory(override);
    final localAppData = env['LOCALAPPDATA']?.trim() ?? '';
    if (localAppData.isNotEmpty) {
      return Directory(
        '$localAppData${Platform.pathSeparator}Gerald'
        '${Platform.pathSeparator}wakeword',
      );
    }
    return Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}Gerald'
      '${Platform.pathSeparator}wakeword',
    );
  }

  @override
  Future<WakeWordAssets> ensureInstalled(WakeWordConfig config) async {
    final sep = Platform.pathSeparator;
    final dir = Directory('${resolveRoot().path}$sep${config.assetVersion}');
    await dir.create(recursive: true);

    final manifestPath = '${dir.path}${sep}manifest.json';
    final manifestText = await _installText(config.manifestAsset, manifestPath);

    final List<WakeWordModel> models;
    try {
      models = parseWakeWordManifest(manifestText);
    } on FormatException catch (error) {
      throw StateError('Wake word manifest is invalid: ${error.message}');
    }
    final model = findWakeWordModel(models, config.modelId);
    if (model == null) {
      throw StateError(
        'Wake word model "${config.modelId}" is not in the bundled manifest.',
      );
    }

    final melPath = await _installAsset(
      config.assetPath(config.melFile),
      '${dir.path}$sep${config.melFile}',
    );
    final embPath = await _installAsset(
      config.assetPath(config.embeddingFile),
      '${dir.path}$sep${config.embeddingFile}',
    );
    final headPath = await _installAsset(
      config.assetPath(model.file),
      '${dir.path}$sep${model.file}',
    );

    _pruneOldVersions(dir);

    return WakeWordAssets(
      manifest: manifestPath,
      mel: melPath,
      embedding: embPath,
      head: headPath,
      model: model,
    );
  }

  /// Best-effort removal of other version directories next to [keep].
  void _pruneOldVersions(Directory keep) {
    try {
      final root = keep.parent;
      if (!root.existsSync()) return;
      for (final entity in root.listSync()) {
        if (entity is Directory && entity.path != keep.path) {
          try {
            entity.deleteSync(recursive: true);
          } catch (_) {
            // Pruning is best effort only.
          }
        }
      }
    } catch (_) {
      // Pruning is best effort only.
    }
  }

  Future<String> _installText(String asset, String targetPath) async {
    final data = await _assetLoader(asset);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    if (!_matchesSize(targetPath, bytes.length)) {
      await _writeBytes(targetPath, bytes);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<String> _installAsset(String asset, String targetPath) async {
    final data = await _assetLoader(asset);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    if (!_matchesSize(targetPath, bytes.length)) {
      await _writeBytes(targetPath, bytes);
    }
    return targetPath;
  }

  bool _matchesSize(String path, int expected) {
    final file = File(path);
    try {
      if (!file.existsSync()) return false;
      return file.lengthSync() == expected;
    } catch (_) {
      return false;
    }
  }

  Future<void> _writeBytes(String targetPath, Uint8List bytes) async {
    final temp = File('$targetPath.tmp');
    await temp.writeAsBytes(bytes, flush: true);
    final target = File(targetPath);
    try {
      if (target.existsSync()) await target.delete();
      await temp.rename(targetPath);
    } catch (_) {
      await target.writeAsBytes(bytes, flush: true);
      try {
        if (temp.existsSync()) await temp.delete();
      } catch (_) {
        // Best-effort cleanup only.
      }
    }
  }
}

/// Wraps one ONNX session as a [ModelRunner]; every `OrtValue` is disposed.
ModelRunner _sessionRunner(OrtSession session) {
  return (Float32List input, List<int> shape) async {
    final inputValue = await OrtValue.fromList(input, shape);
    final outputs = await session.run({session.inputNames.first: inputValue});
    await inputValue.dispose();
    final outValue = outputs[session.outputNames.first]!;
    final flat = await outValue.asFlattenedList();
    for (final v in outputs.values) {
      await v.dispose();
    }
    return flat.map((e) => (e as num).toDouble()).toList(growable: false);
  };
}

/// ONNX Runtime implementation of [KeywordSpotterAdapter] using the
/// Wakekit/openWakeWord model chain (mel -> embedding -> trained head).
///
/// This is the only class that touches `package:flutter_onnxruntime`.
class WakekitKeywordSpotterAdapter implements KeywordSpotterAdapter {
  OnnxRuntime? _runtime;
  OrtSession? _melSession;
  OrtSession? _embSession;
  OrtSession? _headSession;
  WakekitPipeline? _pipeline;
  String _loadedModelId = '';
  String? _pendingHit;
  Object? _lastError;
  double _peakScore = 0;

  /// Optional test seams; every override defaults to the real ONNX Runtime
  /// path. `*RunnerOverride` lets a test drive the pipeline without the
  /// platform plugin (no session is opened at all when all three are set).
  WakekitKeywordSpotterAdapter({
    Future<OrtSession> Function(OnnxRuntime runtime, String path)?
    createSessionOverride,
    Future<Uint8List> Function(String path)? readBytesOverride,
    ModelRunner? melRunnerOverride,
    ModelRunner? embRunnerOverride,
    ModelRunner? headRunnerOverride,
  }) : _createSession = createSessionOverride,
       _readBytes = readBytesOverride,
       _melRunner = melRunnerOverride,
       _embRunner = embRunnerOverride,
       _headRunner = headRunnerOverride;

  final Future<OrtSession> Function(OnnxRuntime runtime, String path)?
  _createSession;
  final Future<Uint8List> Function(String path)? _readBytes;
  final ModelRunner? _melRunner;
  final ModelRunner? _embRunner;
  final ModelRunner? _headRunner;

  @override
  String get loadedModelId => _loadedModelId;

  @override
  bool get failed => _lastError != null || (_pipeline?.disposed ?? false);

  /// Last pipeline/runner error, or `null` when healthy.
  @override
  Object? get lastError => _lastError;

  /// Current applied score threshold (diagnostics/tests).
  double? get appliedThreshold => _pipeline?.threshold;

  /// Decoded 80 ms steps since the last stream reset (diagnostics/tests).
  int get decodedSteps => _pipeline?.steps ?? 0;

  @override
  double takePeakScore() {
    final peak = _peakScore;
    _peakScore = 0;
    return peak;
  }

  @override
  Future<void> initialize() async {
    // No global native binding step: flutter_onnxruntime is plugin-managed and
    // the `OnnxRuntime` handle is created lazily when a real session is opened.
  }

  @override
  Future<void> createSpotter(WakeWordConfig config, WakeWordAssets assets) async {
    await destroy();
    try {
      final ModelRunner runMel;
      final ModelRunner runEmb;
      final ModelRunner runHead;
      final melOverride = _melRunner;
      final embOverride = _embRunner;
      final headOverride = _headRunner;
      if (melOverride != null && embOverride != null && headOverride != null) {
        // Test seam: drive the pipeline without opening real sessions, so no
        // `OnnxRuntime` handle (and no platform channel) is ever touched.
        runMel = melOverride;
        runEmb = embOverride;
        runHead = headOverride;
      } else {
        final runtime = _runtime ??= OnnxRuntime();
        // Assigned to the fields immediately so a failure part-way through
        // still closes whatever already opened (see the catch below).
        final mel = _melSession = await _open(runtime, assets.mel);
        final emb = _embSession = await _open(runtime, assets.embedding);
        final head = _headSession = await _open(runtime, assets.head);
        runMel = _sessionRunner(mel);
        runEmb = _sessionRunner(emb);
        runHead = _sessionRunner(head);
      }
      final headBytes = await _readHeadBytes(assets.head);
      final embWin = readHeadInputWindow(headBytes);
      final threshold = effectiveWakeThreshold(
        modelThreshold: assets.model.threshold,
        sensitivity: config.normalized().threshold,
      );
      _loadedModelId = assets.model.id;
      _pendingHit = null;
      _lastError = null;
      _peakScore = 0;
      _pipeline = WakekitPipeline(
        runMel: runMel,
        runEmb: runEmb,
        runHead: runHead,
        embWin: embWin,
        threshold: threshold,
        onScore: (score, _) {
          if (score > _peakScore) _peakScore = score;
        },
        onHit: (score) {
          if (score > _peakScore) _peakScore = score;
          _pendingHit = _loadedModelId;
        },
        onError: (error) {
          _lastError = error;
        },
      );
    } catch (error) {
      await destroy();
      _lastError = error;
      rethrow;
    }
  }

  Future<OrtSession> _open(OnnxRuntime runtime, String path) {
    final override = _createSession;
    if (override != null) return override(runtime, path);
    return runtime.createSession(path);
  }

  Future<Uint8List> _readHeadBytes(String path) async {
    final override = _readBytes;
    if (override != null) return override(path);
    return File(path).readAsBytes();
  }

  @override
  Future<void> acceptWaveform(Float32List samples, int sampleRate) async {
    final pipeline = _pipeline;
    if (pipeline == null || pipeline.disposed) return;
    final audio = sampleRate == WakekitPipeline.sampleRate
        ? samples
        : resampleLinear(samples, sampleRate, WakekitPipeline.sampleRate);
    await pipeline.feed(audio);
  }

  @override
  Future<String> pollKeyword() async {
    final hit = _pendingHit;
    if (hit == null || hit.isEmpty) return '';
    _pendingHit = null;
    return hit;
  }

  /// Clears only the pending hit — the mel/embedding ring buffers stay warm so
  /// the detector is not deaf for the ~2 s warm-up after every hit.
  @override
  Future<void> reset() async {
    _pendingHit = null;
  }

  /// Drops buffered audio and features (start/stop/reload/tests).
  @override
  Future<void> resetStream() async {
    _pendingHit = null;
    _peakScore = 0;
    _pipeline?.resetStream();
  }

  @override
  Future<void> destroy() async {
    final pipeline = _pipeline;
    _pipeline = null;
    pipeline?.markDisposed();
    final mel = _melSession;
    final emb = _embSession;
    final head = _headSession;
    _melSession = null;
    _embSession = null;
    _headSession = null;
    _loadedModelId = '';
    _pendingHit = null;
    for (final session in [mel, emb, head]) {
      if (session == null) continue;
      try {
        await session.close();
      } catch (_) {
        // Session disposal is best effort.
      }
    }
  }
}

/// Wake-word listener boundary used by the voice controller.
abstract class WakeWordService {
  /// Emitted normalized labels (`gerald`, `hey_gerald`) for each detection.
  Stream<String> get detections;

  /// True only while the microphone is open and audio is being decoded.
  bool get isRunning;

  /// Current lifecycle state.
  WakeListenerState get state;

  /// Last startup/runtime error, or empty when healthy.
  String get lastError;

  /// Classified form of [lastError] (`capture` vs `model`), or `null` when
  /// healthy or when a test double does not classify. The voice controller
  /// only retries [WakeListenerFailureKind.capture].
  WakeListenerFailure? get lastFailure => null;

  /// Starts listening. Idempotent; concurrent calls share one start. Startup
  /// failures are recorded in [lastError] instead of being thrown.
  ///
  /// [device] pins one capture endpoint for this attempt; `null` uses the
  /// system default. The service performs exactly one attempt — device
  /// rotation and timing belong to the caller.
  Future<void> start({InputDevice? device});

  /// Stops listening and releases the microphone. Idempotent and safe while
  /// [start] is in flight.
  Future<void> stop();

  /// Frees native objects and releases the microphone permanently.
  Future<void> dispose();

  /// Applies [config] on the next start.
  void updateConfig(WakeWordConfig config);

  /// Capture endpoints the platform reports. Never throws; an enumeration
  /// failure or an unsupported platform yields a const empty list.
  Future<List<InputDevice>> availableInputDevices() async =>
      const <InputDevice>[];

  /// Remembers the device that last worked (in memory only; never persisted).
  void rememberInputDevice(InputDevice device) {}

  /// Drops the remembered device (listener stopped / settings changed).
  void forgetInputDevice() {}

  /// Re-resolves the remembered device against [devices] (id, then a unique
  /// label match); `null` means "use the system default".
  InputDevice? resolveRememberedDevice(List<InputDevice> devices) => null;
}

/// Default [WakeWordService]: owns its own microphone capture, mirrors the
/// bundled Wakekit models to disk, and scores PCM16 blocks with ONNX Runtime.
class WakekitWakeWordService implements WakeWordService {
  WakekitWakeWordService({
    WakeWordConfig config = const WakeWordConfig(),
    MicrophoneCaptureService? microphone,
    WakeWordAssetInstaller? installer,
    KeywordSpotterAdapter? adapter,
    DateTime Function()? clock,
    CaptureVolumeGuard? volumeGuard,
  }) : _config = config.normalized(),
       _microphone = microphone ?? MicrophoneCaptureService(),
       _installer = installer ?? FlutterWakeWordAssetInstaller(),
       _adapter = adapter ?? WakekitKeywordSpotterAdapter(),
       _clock = clock ?? DateTime.now,
       _volumeGuard = volumeGuard;

  /// Microphone capture; owned and disposed by this service (a single
  /// instance owns exactly one capture session).
  final MicrophoneCaptureService _microphone;
  final WakeWordAssetInstaller _installer;
  final KeywordSpotterAdapter _adapter;
  final DateTime Function() _clock;

  /// Best-effort Windows capture-volume guard. `null` (the default) disables
  /// it, so tests and non-Windows hosts never touch the runner channel.
  final CaptureVolumeGuard? _volumeGuard;

  final StreamController<String> _detections =
      StreamController<String>.broadcast();

  WakeWordConfig _config;
  WakeListenerState _state = WakeListenerState.off;
  String _lastError = '';
  WakeListenerFailure? _lastFailure;
  bool _nativeInitialized = false;
  bool _spotterCreated = false;
  String _spotterModelId = '';
  bool _disposed = false;
  bool _running = false;
  int _startToken = 0;

  /// Bumped by every `stop()` so an in-flight [start] knows it was cancelled
  /// and must not open a microphone stream afterwards.
  int _stopEpoch = 0;
  Future<void>? _startFuture;
  Future<void>? _stopFuture;
  StreamSubscription<Uint8List>? _micSub;
  Pcm16ToFloat32 _converter = Pcm16ToFloat32();
  DateTime? _lastDetectionAt;
  Future<void> _queue = Future<void>.value();

  /// Diagnostics-only counters (see [_wakeDiagnostics]); never read by the
  /// production decision path.
  int _audioChunks = 0;
  int _audioBytes = 0;
  int _decodedChunks = 0;
  double _peakSample = 0;

  /// Silence-liveness state for the current open (see
  /// [kDetectSilentWakeStream]): armed only for an open performed inside a
  /// controller retry round, and only active until the window expires.
  DateTime? _livenessDeadline;
  bool _livenessArmed = false;
  bool _livenessTripped = false;
  bool _livenessPeakSeen = false;

  /// Peak magnitude (16-bit LSBs) observed since the current open armed the
  /// silence liveness check; 0 means every sample so far was digital zero.
  int _livenessPeak = 0;

  /// Last device that opened a working stream (id + label, in memory only —
  /// WASAPI endpoint ids churn across re-plugs and default-device flips).
  String _lastGoodDeviceId = '';
  String _lastGoodDeviceLabel = '';

  @override
  Stream<String> get detections => _detections.stream;

  @override
  bool get isRunning => _running && _state == WakeListenerState.listening;

  @override
  WakeListenerState get state => _state;

  @override
  String get lastError => _lastError;

  @override
  WakeListenerFailure? get lastFailure => _lastFailure;

  /// Remembered working-device id, or empty (diagnostics/tests).
  String get lastGoodDeviceId => _lastGoodDeviceId;

  /// Remembered working-device label, or empty (diagnostics/tests).
  String get lastGoodDeviceLabel => _lastGoodDeviceLabel;

  /// Currently configured model/sensitivity/gap.
  WakeWordConfig get config => _config;

  @override
  Future<List<InputDevice>> availableInputDevices() async {
    try {
      final devices = await _microphone.availableInputDevices();
      return List<InputDevice>.unmodifiable(devices);
    } catch (error) {
      debugPrint('Gerald wake: listInputDevices failed: $error');
      return const <InputDevice>[];
    }
  }

  @override
  void rememberInputDevice(InputDevice device) {
    _lastGoodDeviceId = device.id;
    _lastGoodDeviceLabel = device.label;
  }

  @override
  void forgetInputDevice() {
    _lastGoodDeviceId = '';
    _lastGoodDeviceLabel = '';
  }

  /// Re-resolves the remembered device against [devices] by id, then by
  /// label. Returns `null` (= use the system default) when nothing matches or
  /// when a label match is ambiguous (two identical USB mics).
  @override
  InputDevice? resolveRememberedDevice(List<InputDevice> devices) {
    final id = _lastGoodDeviceId;
    if (id.isNotEmpty) {
      for (final device in devices) {
        if (device.id == id) return device;
      }
    }
    final label = _lastGoodDeviceLabel;
    if (label.isNotEmpty) {
      final matches = [
        for (final device in devices)
          if (device.label == label) device,
      ];
      if (matches.length == 1) return matches.single;
    }
    return null;
  }

  @override
  void updateConfig(WakeWordConfig config) {
    final next = config.normalized();
    final modelChanged = next.modelId != _config.modelId;
    _config = next;
    // A phrase switch while the listener is already decoding must not keep
    // scoring the old head. Reload behind the decode queue so a chunk is never
    // fed to a half-replaced pipeline; a failure lands in failed/lastError
    // exactly like a startup failure.
    if (modelChanged && _running && _spotterModelId != next.modelId) {
      _queue = _queue.then((_) => _reloadSpotter());
    }
  }

  /// Replaces the loaded head for the current [config] while running.
  Future<void> _reloadSpotter() async {
    if (_disposed || !_running) return;
    try {
      final config = _config;
      final assets = await _installer.ensureInstalled(config);
      if (_disposed || !_running) return;
      _spotterCreated = false;
      _spotterModelId = '';
      try {
        await _adapter.destroy();
      } catch (_) {
        // A fresh spotter replaces it anyway.
      }
      await _adapter.createSpotter(config, assets);
      _spotterCreated = true;
      _spotterModelId = assets.modelId;
      _logModelLoaded(config, assets);
    } catch (error) {
      _running = false;
      _fail(
        WakeListenerFailureKind.model,
        WakeListenerPhase.modelLoad,
        error,
      );
      unawaited(_releaseCapture());
    }
  }

  /// Diagnostics: active model, head file, applied and persisted thresholds.
  void _logModelLoaded(WakeWordConfig config, WakeWordAssets assets) {
    if (!_wakeDiagnostics) return;
    final applied = effectiveWakeThreshold(
      modelThreshold: assets.model.threshold,
      sensitivity: config.threshold,
    );
    debugPrint(
      'Gerald wake: model=${assets.modelId} head=${assets.model.file} '
      'threshold=${applied.toStringAsFixed(3)} '
      'sensitivity=${config.threshold.toStringAsFixed(3)}',
    );
  }

  @override
  Future<void> start({InputDevice? device}) {
    if (_disposed) return Future<void>.value();
    final inFlight = _startFuture;
    if (inFlight != null) return inFlight;
    if (_running) return Future<void>.value();
    // Store the *shared* future (not the raw `_start()` result) so concurrent
    // callers receive the identical Future and only one start ever runs.
    late final Future<void> future;
    future = _start(device).whenComplete(() {
      if (identical(_startFuture, future)) _startFuture = null;
    });
    _startFuture = future;
    return future;
  }

  /// True when a `stop()`/`dispose()` landed after this start began.
  bool _cancelled(int token, int epoch) =>
      _disposed || token != _startToken || epoch != _stopEpoch;

  Future<void> _start([InputDevice? device]) async {
    _lastError = '';
    _lastFailure = null;
    final token = ++_startToken;
    final epoch = _stopEpoch;
    _setState(WakeListenerState.starting);
    // Best-effort capture-volume guard: the wake listener re-starts after every
    // voice turn, so this re-asserts the mic gain for free. Deliberately
    // fire-and-forget — it must never delay or fail this start (the guard is
    // itself rate limited to one native call per 20 s and never throws).
    final guard = _volumeGuard;
    if (guard != null) {
      unawaited(guard.ensure());
    }
    // Failure phases are classified by *where* the throw happened, never by
    // parsing an exception message: model/asset phases are deterministic,
    // capture phases are retryable.
    var phase = WakeListenerPhase.modelLoad;
    try {
      if (!_nativeInitialized) {
        await _adapter.initialize();
        _nativeInitialized = true;
      }
      if (_cancelled(token, epoch)) {
        _releaseIfRaced(token, epoch);
        return;
      }
      final config = _config;
      final assets = await _installer.ensureInstalled(config);
      if (_cancelled(token, epoch)) {
        _releaseIfRaced(token, epoch);
        return;
      }
      // A phrase switch (or a dead spotter) requires a fresh head: destroy the
      // old sessions first so the new phrase's head is what actually scores.
      if (_spotterCreated &&
          (_spotterModelId != assets.modelId || _adapter.failed)) {
        _spotterCreated = false;
        _spotterModelId = '';
        try {
          await _adapter.destroy();
        } catch (_) {
          // Recreating the spotter replaces it anyway.
        }
      }
      if (!_spotterCreated) {
        await _adapter.createSpotter(config, assets);
        _spotterCreated = true;
        _spotterModelId = assets.modelId;
        _logModelLoaded(config, assets);
      } else {
        // Same head: just flush the feature buffers for a clean stream.
        await _adapter.resetStream();
      }
      if (_cancelled(token, epoch)) {
        // stop()/dispose() raced the startup; never open the microphone.
        _releaseIfRaced(token, epoch);
        return;
      }
      // Every model/asset step succeeded: from here on a failure is a capture
      // failure (endpoint busy/gone), which the controller retries.
      phase = WakeListenerPhase.open;
      final stream = await _microphone.startPcm16Stream(device: device);
      if (_cancelled(token, epoch)) {
        // Stop won the race after the mic opened; release it again.
        await _safeMicrophoneStop();
        _releaseIfRaced(token, epoch);
        return;
      }
      _converter = Pcm16ToFloat32();
      _lastDetectionAt = null;
      _audioChunks = 0;
      _audioBytes = 0;
      _decodedChunks = 0;
      _peakSample = 0;
      _armLiveness(device);
      _running = true;
      _setState(WakeListenerState.listening);
      _micSub = stream.listen(
        _onAudio,
        onError: _onAudioError,
        cancelOnError: false,
      );
    } catch (error) {
      _running = false;
      _fail(
        phase == WakeListenerPhase.modelLoad
            ? WakeListenerFailureKind.model
            : WakeListenerFailureKind.capture,
        phase,
        error,
      );
      // Best effort: release anything that may have opened.
      await _safeMicrophoneStop();
    }
  }

  /// Arms the silence liveness check for this open.
  ///
  /// Only an open that pinned a specific [device] is watched: a normal cold
  /// start on the system default (`start()` with no device, which is how the
  /// controller's `_applyWakeListenerState` starts the listener) is never
  /// reclassified. A trip is possible at most once per open, so a genuinely
  /// silent user on a device we just rotated to can never cause oscillation.
  ///
  /// Deliberate gap: the retry round tries the system default (`null`) LAST,
  /// and a `null` open is indistinguishable here from a cold start — `start()`
  /// carries no "this is a retry attempt" flag. Arming on `null` would
  /// reclassify every cold start's stream, so the `null` candidate stays
  /// unwatched; pinning the named endpoints first is the fix for a
  /// flipped-default capture.
  void _armLiveness(InputDevice? device) {
    // A pinned device means the caller is walking a retry round.
    final armed = kDetectSilentWakeStream && device != null;
    _livenessArmed = armed;
    _livenessTripped = false;
    _livenessPeakSeen = false;
    _livenessPeak = 0;
    _livenessDeadline = armed ? _clock().add(kSilentWakeStreamWindow) : null;
  }

  void _disarmLiveness() {
    _livenessArmed = false;
    _livenessTripped = false;
    _livenessPeakSeen = false;
    _livenessPeak = 0;
    _livenessDeadline = null;
  }

  /// Records the failure, classifies it, logs one bounded line and drops to
  /// `failed`. Every `_lastError`/failed-state site goes through here so no
  /// failure is left unclassified.
  void _fail(
    WakeListenerFailureKind kind,
    String phase,
    Object error,
  ) {
    final failure = WakeListenerFailure(
      kind: kind,
      phase: phase,
      message: _describe(error),
    );
    _lastError = failure.message;
    _lastFailure = failure;
    _disarmLiveness();
    debugPrint(
      'Gerald wake: failure kind=${kind.name} phase=$phase '
      'message="${failure.message}"',
    );
    _setState(WakeListenerState.failed);
  }

  /// Reclassifies a stream that opened but fed digital silence for the whole
  /// liveness window (`_onAudioError` shape: release and drop to failed).
  void _failSilentStream() {
    _running = false;
    _fail(
      WakeListenerFailureKind.capture,
      WakeListenerPhase.streamSilence,
      StateError(
        'Wake word microphone stream delivered no audio '
        '(${kSilentWakeStreamWindow.inSeconds}s of digital silence).',
      ),
    );
    unawaited(_releaseCapture());
  }

  /// After a raced start/stop, only clear the transient `starting` state; a
  /// newer `start()` (different token or epoch) must keep its own state.
  void _releaseIfRaced(int token, int epoch) {
    final current = token == _startToken && epoch == _stopEpoch;
    if (current && _state == WakeListenerState.starting) {
      _setState(WakeListenerState.off);
    }
  }

  void _onAudioError(Object error, StackTrace stackTrace) {
    // A live audio error drops us out of listening; the controller sees the
    // state change through the next sync and can retry (capture failure).
    _running = false;
    _fail(WakeListenerFailureKind.capture, WakeListenerPhase.stream, error);
    unawaited(_releaseCapture());
  }

  void _onAudio(Uint8List bytes) {
    if (!_running || _state != WakeListenerState.listening) return;
    _audioChunks++;
    _audioBytes += bytes.length;
    if (_livenessArmed && !_livenessTripped) _checkLiveness(bytes);
    // Serialize decoding so chunks are never fed out of order and a slow
    // decode can never overlap the next one.
    _queue = _queue.then((_) => _decode(bytes));
  }

  /// Silence liveness: the stream opened inside a retry round and the window
  /// has fully elapsed. The trim condition is an EXACT digital zero across the
  /// whole window (`_peakSample == 0`, every 16-bit sample of every chunk was
  /// 0) — a real microphone noise floor is non-zero, so this never fires on a
  /// quiet room.
  void _checkLiveness(Uint8List bytes) {
    final magnitude = _peakMagnitude(bytes);
    if (magnitude > _livenessPeak) _livenessPeak = magnitude;
    _peakSample = _livenessPeak.toDouble();
    if (_livenessPeak > 0) {
      _livenessPeakSeen = true;
      return;
    }
    final deadline = _livenessDeadline;
    if (deadline == null || _clock().isBefore(deadline)) return;
    _livenessTripped = true;
    if (_livenessPeakSeen) return;
    _failSilentStream();
  }

  /// Peak absolute magnitude (as 16-bit LSBs) of one PCM16 chunk.
  static int _peakMagnitude(Uint8List bytes) {
    final view = ByteData.sublistView(bytes);
    var peak = 0;
    for (var offset = 0;
        offset + 1 < bytes.length;
        offset += PcmChunker.bytesPerSample) {
      final sample = view.getInt16(offset, Endian.little);
      final magnitude = sample < 0 ? -sample : sample;
      if (magnitude > peak) peak = magnitude;
    }
    return peak;
  }

  Future<void> _decode(Uint8List bytes) async {
    if (!_running || _state != WakeListenerState.listening) return;
    try {
      final samples = _converter.convert(bytes);
      if (samples.isEmpty) return;
      await _adapter.acceptWaveform(samples, _config.sampleRate);
      if (_adapter.failed) {
        throw StateError(
          'Wake word head failed: ${_adapter.lastError ?? 'inference error'}',
        );
      }
      if (!_running || _state != WakeListenerState.listening) return;
      final raw = await _adapter.pollKeyword();
      if (_wakeDiagnostics) _logDecodeProgress(samples);
      if (raw.trim().isEmpty) return;
      if (_wakeDiagnostics) {
        debugPrint('Gerald wake: keyword result "$raw"');
      }
      // Clear only the pending hit so the feature buffers stay warm.
      await _adapter.reset();
      _maybeEmit(raw);
    } catch (error) {
      _running = false;
      _fail(WakeListenerFailureKind.capture, WakeListenerPhase.stream, error);
      unawaited(_releaseCapture());
    }
  }

  /// Debug/profile diagnostics: every [diagnosticsChunkInterval] decoded chunks,
  /// log enough of the input path to prove audio is actually flowing into the
  /// spotter (chunk/byte/sample counts, peak amplitude, active model and peak
  /// head score). Never logs audio content or user data.
  void _logDecodeProgress(Float32List samples) {
    _decodedChunks++;
    for (final sample in samples) {
      final magnitude = sample.abs();
      if (magnitude > _peakSample) _peakSample = magnitude;
    }
    if (_decodedChunks % diagnosticsChunkInterval != 0) return;
    final peakScore = _adapter.takePeakScore();
    debugPrint(
      'Gerald wake: mic chunks=$_audioChunks bytes=$_audioBytes '
      'decoded=$_decodedChunks samples=${samples.length} '
      'peak=${_peakSample.toStringAsFixed(4)} '
      'model=${_spotterModelId.isEmpty ? _config.modelId : _spotterModelId} '
      'score=${peakScore.toStringAsFixed(4)}',
    );
    _peakSample = 0;
  }

  void _maybeEmit(String raw) {
    if (!_running || _state != WakeListenerState.listening) return;
    final label = normalizeWakeWordLabel(raw);
    if (label.isEmpty) return;
    final now = _clock();
    final last = _lastDetectionAt;
    if (last != null && now.difference(last) < _config.minDetectionGap) {
      return;
    }
    _lastDetectionAt = now;
    if (!_detections.isClosed) _detections.add(label);
  }

  @override
  Future<void> stop() {
    final inFlight = _stopFuture;
    if (inFlight != null) return inFlight;
    late final Future<void> future;
    future = _stop().whenComplete(() {
      if (identical(_stopFuture, future)) _stopFuture = null;
    });
    _stopFuture = future;
    return future;
  }

  Future<void> _stop() async {
    // Cancels any in-flight start: it compares the epoch and bails out before
    // opening the microphone.
    _stopEpoch++;
    _running = false;
    if (_state == WakeListenerState.listening ||
        _state == WakeListenerState.starting) {
      _setState(WakeListenerState.suspended);
    }
    await _releaseCaptureQuietly();
    // Wait for an in-flight start to unwind (it observes the cancellation and
    // releases anything it opened) without waiting on ourselves.
    await _awaitStart();
    if (!_disposed &&
        _state != WakeListenerState.failed &&
        _state != WakeListenerState.off) {
      _setState(WakeListenerState.off);
    }
  }

  /// Awaits an in-flight [start] without ever propagating its errors.
  Future<void> _awaitStart() async {
    final start = _startFuture;
    if (start == null) return;
    try {
      await start;
    } catch (_) {
      // start() records its own errors.
    }
  }

  /// Releases the mic stream/listener, never throwing. Used by [dispose],
  /// where a failed microphone stop must not block native cleanup.
  Future<void> _releaseCaptureQuietly() async {
    try {
      await _releaseCapture();
    } catch (_) {
      // Capture release is best effort.
    }
  }

  Future<void> _releaseCapture() async {
    final sub = _micSub;
    _micSub = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {
        // Cancellation is best effort.
      }
    }
    await _safeMicrophoneStop();
  }

  Future<void> _safeMicrophoneStop() async {
    try {
      await _microphone.stop();
    } catch (_) {
      // Stopping an already-stopped recorder is not useful noise.
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _stopEpoch++;
    _running = false;
    // Cancels and unwinds any in-flight start before anything is freed.
    await _awaitStart();
    // The live listener/mic stream is torn down first; errors are swallowed so
    // native disposal below always runs.
    await _releaseCaptureQuietly();
    if (_spotterCreated) {
      _spotterCreated = false;
      _spotterModelId = '';
      try {
        await _adapter.destroy();
      } catch (_) {
        // Native disposal is best effort.
      }
    }
    try {
      await _microphone.dispose();
    } catch (_) {
      // Best effort.
    }
    if (!_detections.isClosed) await _detections.close();
    _state = WakeListenerState.off;
  }

  void _setState(WakeListenerState next) {
    final previous = _state;
    _state = next;
    if (!_wakeDiagnostics || previous == next) return;
    if (next == WakeListenerState.failed) {
      debugPrint(
        'Gerald wake: state $previous -> failed lastError="$_lastError"',
      );
    } else {
      debugPrint('Gerald wake: state $previous -> $next');
    }
  }

  static String _describe(Object error) {
    final text = error.toString();
    return text.isEmpty ? 'Wake word listener failed.' : text;
  }

  /// Visible for tests: the current adapter instance.
  KeywordSpotterAdapter get adapterForTest => _adapter;
}
