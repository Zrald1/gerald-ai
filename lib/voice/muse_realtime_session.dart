import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'microphone_capture_service.dart';
import 'muse_realtime_audio.dart';
import 'muse_realtime_client.dart';
import 'voice_conversation_controller.dart' show VoicePhase;

/// Runs one agent turn for a delegated request and returns the text the voice
/// model should speak. Injected by the controller so the realtime mode uses the
/// exact same AgentToolLoop + MCP tools + approval gates as the AssemblyAI
/// path.
typedef MuseRealtimeDelegationHandler =
    Future<String> Function(String userText);

/// Builds `session.delegation_instructions` from the live tool surface.
typedef MuseRealtimeDelegationInstructionsBuilder = Future<String> Function();

/// Speech-to-speech turn engine for Muse Realtime Voice mode.
///
/// The realtime model IS the STT+TTS while this mode is on: this class owns
/// mic capture (16 kHz -> resampled to 24 kHz), reply playback over chunked
/// WAVs, the interruption path and the client-side delegation bridge.
class MuseRealtimeSession {
  MuseRealtimeSession({
    required this.client,
    required this.microphone,
    required this.playback,
    required this.onDelegation,
    this.onPhaseChanged,
    this.onUserTranscript,
    this.onAssistantTranscript,
    this.onError,
    this.onSpeechProgress,
    StreamingPcm16Resampler? resampler,
    this.chunkBytes = kDefaultChunkBytes,
    DateTime Function()? clock,
    Duration? micGateTail,
    Duration? keepaliveInterval,
    Duration? reconnectBaseDelay,
    int? maxReconnectAttempts,
    this.bargeInEnabled = true,
    double? bargeInMargin,
    double? bargeInAbsoluteMinRms,
    int? bargeInFrames,
    int? echoFloorHistoryFrames,
  }) : bargeInMargin = bargeInMargin ?? kBargeInMargin,
       bargeInAbsoluteMinRms = bargeInAbsoluteMinRms ?? kBargeInAbsoluteMinRms,
       bargeInFrames = bargeInFrames ?? kBargeInFrames,
       echoFloorHistoryFrames =
           echoFloorHistoryFrames ?? kEchoFloorHistoryFrames,
       resampler = resampler ?? StreamingPcm16Resampler(
          inRate: 16000,
          outRate: kMuseRealtimeSampleRate,
        ),
       micGateTail = micGateTail ?? kMicGateTail,
       keepaliveInterval = keepaliveInterval ?? kKeepaliveInterval,
       reconnectBaseDelay = reconnectBaseDelay ?? kReconnectBaseDelay,
       maxReconnectAttempts =
           maxReconnectAttempts ?? kMaxReconnectAttempts,
       _clock = clock ?? DateTime.now;

  final MuseRealtimeClient client;
  final MicrophoneCaptureService microphone;
  final MuseRealtimePlaybackSink playback;
  final MuseRealtimeDelegationHandler onDelegation;
  final void Function(VoicePhase phase)? onPhaseChanged;
  final void Function(String partial)? onUserTranscript;
  final void Function(String full)? onAssistantTranscript;
  final void Function(String message)? onError;

  /// `(playedFraction)`, approximate: reply WAV bytes played vs received.
  final void Function(double fraction)? onSpeechProgress;

  final StreamingPcm16Resampler resampler;

  /// PCM16 byte count at which buffered reply audio is flushed as one WAV chunk
  /// (24 000 bytes = 0.5 s at 24 kHz mono PCM16).
  final int chunkBytes;

  static const int kDefaultChunkBytes = 24000;

  /// Half-duplex gate (ECHO FIX): after the reply audio has fully drained, keep
  /// the microphone muted for this long so the speaker ring-down tail cannot
  /// leak into the socket and be heard as the user interrupting.
  static const Duration kMicGateTail = Duration(milliseconds: 300);

  /// Cadence of the keepalive silence pump. The docs warn an idle connection
  /// drops after ~2 minutes, so audio must keep flowing for the whole session.
  static const Duration kKeepaliveInterval = Duration(milliseconds: 40);

  /// One 40 ms frame of 16-bit mono silence at 24 kHz.
  static const int kSilenceFrameBytes = 1920;

  /// Consecutive reconnect attempts before the session gives up (bounded so a
  /// dead network cannot spin forever).
  static const int kMaxReconnectAttempts = 5;

  /// Base delay of the linear reconnect backoff.
  static const Duration kReconnectBaseDelay = Duration(milliseconds: 200);

  // --- energy-gated barge-in (feature 2) ---------------------------------

  /// Whether talking over the reply may interrupt it. `false` = pure
  /// half-duplex (mic muted with zeros the whole time the model speaks).
  final bool bargeInEnabled;

  /// How many times above the adaptive echo floor a mic frame must be to count
  /// as the user's voice rather than speaker echo.
  final double bargeInMargin;

  /// Hard lower bound on the trigger level, in int16 RMS.
  ///
  /// 300 is about -40 dBFS: below that even a silent room's noise floor would
  /// sit in the "loud" band on very quiet mics, and real speech at arm's
  /// length measures in the low thousands.
  final double bargeInAbsoluteMinRms;

  /// Consecutive loud frames required before forwarding real mic audio.
  /// 8 frames x ~40 ms = ~320 ms, inside the 250-350 ms window.
  final int bargeInFrames;

  /// How many frames of playback-time mic energy the rolling echo floor
  /// remembers (about 1.5 s at the 40 ms cadence).
  final int echoFloorHistoryFrames;

  static const double kBargeInMargin = 3.0;
  static const double kBargeInAbsoluteMinRms = 300;
  static const int kBargeInFrames = 8;
  static const int kEchoFloorHistoryFrames = 38;

  /// How long the mic stays gated after the reply audio fully drained.
  final Duration micGateTail;

  /// Keepalive silence-pump cadence.
  final Duration keepaliveInterval;

  /// Base delay of the linear reconnect backoff.
  final Duration reconnectBaseDelay;

  /// Bound on consecutive reconnect attempts.
  final int maxReconnectAttempts;

  /// Injectable monotonic clock for the keepalive watchdog and the reconnect
  /// backoff (tests pass a fake so no real time is involved).
  final DateTime Function() _clock;

  StreamSubscription<Uint8List>? _micSub;
  StreamSubscription<Uint8List>? _audioSub;
  StreamSubscription<String>? _userDeltaSub;
  StreamSubscription<String>? _userDoneSub;
  StreamSubscription<String>? _assistantDeltaSub;
  StreamSubscription<void>? _interruptionSub;
  StreamSubscription<void>? _responseCreatedSub;
  StreamSubscription<void>? _audioDoneSub;
  StreamSubscription<String>? _responseDoneSub;
  StreamSubscription<String>? _delegationSub;
  StreamSubscription<MuseRealtimeException>? _errorSub;
  StreamSubscription<MuseRealtimeConnectionState>? _connectionLostSub;

  final BytesBuilder _assistantTranscript = BytesBuilder(copy: false);
  final List<int> _pendingPlaybackList = <int>[];

  String _userPartial = '';
  int _receivedAudioBytes = 0;
  int _playedAudioBytes = 0;
  bool _interrupted = false;
  bool _running = false;
  bool _disposed = false;
  VoicePhase _phase = VoicePhase.idle;
  int _delegationGeneration = 0;

  // --- half-duplex mic gate (echo fix) -----------------------------------
  /// True while the model is speaking (audio deltas arriving or playback not
  /// drained). While set, the mic path appends ZERO-FILLED PCM so the model
  /// never hears its own voice through the speakers.
  bool _gateMic = false;

  /// No mic gate may clear before this instant (speaker ring-down tail).
  DateTime? _gateUntil;

  /// True while a reply is still receiving audio deltas.
  bool _replyStreaming = false;

  /// True while the playback sink still owes us a chunk.
  bool _playbackDraining = false;

  // --- energy-gated barge-in state ---------------------------------------
  /// Rolling window of mic RMS values measured WHILE the gate was closed.
  final List<double> _echoHistory = <double>[];

  /// Consecutive frames above the trigger level.
  int _loudFrames = 0;

  /// Latched: the user is talking over the reply, forward REAL mic audio until
  /// the reply ends. Latched so the audio never flickers between real/zeros.
  bool _bargeInLatched = false;

  /// True while the mic gate is closed (the model is speaking).
  bool get isMicGateClosed => _gateMic;

  /// Current adaptive echo floor.
  ///
  /// Before any playback frame has been measured the floor is SEEDED at
  /// [bargeInAbsoluteMinRms], so the first trigger level is `min * margin`
  /// (900 at the defaults) rather than the bare minimum: a mid-level speaker
  /// echo (say RMS 600) is then correctly classified as echo and folded into
  /// the floor instead of latching barge-in on the very first reply — which
  /// would bring the original self-interruption defect back.
  double get echoFloor {
    if (_echoHistory.isEmpty) return bargeInAbsoluteMinRms;
    final sorted = List<double>.from(_echoHistory)..sort();
    // p90: the loud tail of the echo distribution, so a single quiet frame
    // cannot drop the floor under the real echo level.
    final index = ((sorted.length - 1) * 0.9).round();
    return sorted[index];
  }

  /// True while barge-in is latched for the current reply.
  bool get bargeInActive => _bargeInLatched;

  // --- keepalive / reconnect --------------------------------------------
  Timer? _micWatchdog;

  /// Last time a frame went on the wire (mic frame or synthetic silence).
  DateTime _lastFrameAt = DateTime.now();

  /// True once the user (or the controller) asked to stop: no reconnect.
  bool _userStopped = false;

  /// True after the server rejected the handshake: never reconnect.
  bool _handshakeRejected = false;

  int _reconnectAttempts = 0;
  Timer? _reconnectTimer;

  String _apiKey = '';
  String _instructions = '';
  String _delegationInstructions = '';
  String? _voice;
  int _endpointingDelayMs = kMuseRealtimeEndpointingDelayMs;

  /// True while the mic is gated to silence (diagnostics / tests).
  bool get micGated => _gateMic;

  /// True while a reconnect is scheduled or in flight.
  bool get isReconnecting => _reconnectTimer?.isActive ?? false;

  VoicePhase get phase => _phase;

  /// Latest partial user transcript of the turn in progress.
  String get userTranscript => _userPartial;

  /// Assistant reply transcript accumulated for the current reply.
  String get assistantTranscript =>
      String.fromCharCodes(_assistantTranscript.toBytes());

  bool get isRunning => _running;

  /// Reply bytes received for the current reply (24 kHz mono PCM16).
  int get receivedAudioBytes => _receivedAudioBytes;

  /// Length of the current reply in milliseconds, derived from its PCM bytes.
  int get receivedAudioMs =>
      (_receivedAudioBytes / (kMuseRealtimeSampleRate * 2) * 1000).round();

  double get speechProgress {
    if (_receivedAudioBytes <= 0) return 0;
    final fraction = _playedAudioBytes / _receivedAudioBytes;
    if (fraction < 0) return 0;
    return fraction > 1 ? 1.0 : fraction;
  }

  void _setPhase(VoicePhase next) {
    if (_phase == next) return;
    _phase = next;
    onPhaseChanged?.call(next);
  }

  /// Connects, opens the microphone and starts the conversation.
  Future<void> start({
    required String apiKey,
    required String instructions,
    required String delegationInstructions,
    String? voice,
    int endpointingDelayMs = kMuseRealtimeEndpointingDelayMs,
  }) async {
    if (_running || _disposed) return;
    _running = true;
    _userStopped = false;
    _handshakeRejected = false;
    _reconnectAttempts = 0;
    // Remembered so a transparent auto-reconnect can re-send the handshake.
    _apiKey = apiKey;
    _instructions = instructions;
    _delegationInstructions = delegationInstructions;
    _voice = voice;
    _endpointingDelayMs = endpointingDelayMs;
    _setPhase(VoicePhase.listening);
    try {
      _wireClient();
      await client.connect(
        apiKey: apiKey,
        instructions: instructions,
        delegationInstructions: delegationInstructions,
        voice: voice,
        endpointingDelayMs: endpointingDelayMs,
      );
      final micStream = await microphone.startPcm16Stream();
      _micSub = micStream.listen(
        _handleMicBytes,
        onError: (Object error, StackTrace stackTrace) {
          onError?.call('Microphone capture failed: ${error.runtimeType}');
        },
      );
      _startKeepAlive();
    } catch (error) {
      _running = false;
      _setPhase(VoicePhase.error);
      await _cleanup();
      rethrow;
    }
  }

  /// Starts the keepalive watchdog: if no frame went out for more than one
  /// interval (mic starved, mic closed, thinking/delegation), synthesize a
  /// 40 ms silence frame so the socket never idles.
  void _startKeepAlive() {
    _micWatchdog?.cancel();
    _lastFrameAt = _clock();
    _micWatchdog = Timer.periodic(keepaliveInterval, (_) {
      if (!_running || _disposed) return;
      // The ring-down tail elapses on the clock, so re-check the gate on every
      // tick even when no mic frames arrive.
      _maybeOpenMicGate();
      final elapsed = _clock().difference(_lastFrameAt);
      if (elapsed >= keepaliveInterval) {
        _appendSilenceFrame();
      }
    });
  }

  void _appendSilenceFrame() {
    if (!_running || _disposed) return;
    _lastFrameAt = _clock();
    client.sendAudio(Uint8List(kSilenceFrameBytes));
  }

  void _wireClient() {
    _errorSub ??= client.errors.listen((error) {
      if (_disposed) return;
      // A rejected handshake is an auth/param failure: surface it, never retry.
      if (error is MuseRealtimeHandshakeException) {
        _handshakeRejected = true;
        _running = false;
        _stopKeepAlive();
        onError?.call(error.message);
        _setPhase(VoicePhase.error);
        return;
      }
      // A rejected EVENT leaves the session open (the spec says so): surface
      // the message but keep the conversation running.
      onError?.call(error.message);
    });
    _connectionLostSub ??= client.connectionLost.listen((_) {
      if (_disposed || !_running || _userStopped) return;
      // Established connection dropped (server close / socket error / idle
      // drop): reconnect transparently behind the user's back.
      _scheduleReconnect();
    });
    _audioSub ??= client.audioOut.listen(_handleReplyAudio);
    _userDeltaSub ??= client.userTranscriptDelta.listen((delta) {
      if (_interrupted) return;
      _userPartial = '$_userPartial$delta';
      onUserTranscript?.call(_userPartial);
    });
    _userDoneSub ??= client.userTranscriptCompleted.listen((text) {
      if (text.trim().isNotEmpty) {
        _userPartial = text.trim();
        onUserTranscript?.call(_userPartial);
      }
    });
    _assistantDeltaSub ??= client.assistantTranscriptDelta.listen((delta) {
      _assistantTranscript.add(delta.codeUnits);
      final callback = onAssistantTranscript;
      if (callback != null) callback(assistantTranscript);
    });
    _interruptionSub ??= client.interruption.listen((_) {
      // The user started talking (possibly over a reply): the server already
      // stopped the reply, so drop buffered audio and stop playback NOW.
      unawaited(_handleInterruption());
    });
    _responseCreatedSub ??= client.responseCreated.listen((_) {
      _interrupted = false;
      _replyStreaming = true;
      _closeMicGate();
      // A fresh reply starts with a clean echo floor and no latch.
      _resetBargeIn();
      _receivedAudioBytes = 0;
      _playedAudioBytes = 0;
      _pendingPlaybackList.clear();
      _assistantTranscript.clear();
      _setPhase(VoicePhase.speaking);
    });
    _audioDoneSub ??= client.responseAudioDone.listen((_) {
      _replyStreaming = false;
      unawaited(_flushPlaybackBuffer(force: true));
    });
    _responseDoneSub ??= client.responseDone.listen((status) {
      _replyStreaming = false;
      unawaited(_flushPlaybackBuffer(force: true));
      // NOTE: the barge-in latch / echo floor are reset when the mic gate
      // actually opens (see [_maybeOpenMicGate]), not here: reply audio may
      // still be playing after `response.done`, and the user must still be able
      // to interrupt it (the latch must survive the playback tail).
      if (_phase != VoicePhase.error) _setPhase(VoicePhase.listening);
    });
    _delegationSub ??= client.delegationCreated.listen((delegationId) {
      unawaited(_handleDelegation(delegationId));
    });
  }

  /// HALF-DUPLEX MIC GATE (echo fix).
  ///
  /// While reply audio is arriving or still playing, the live microphone is
  /// replaced with ZERO-FILLED PCM (never stopped — see [_startKeepAlive]).
  /// That is what stops the model from hearing its own TTS through the
  /// speakers and treating it as the user interrupting, which used to cut the
  /// conversation off in a loop.
  ///
  /// CONSEQUENCE (accepted trade, v1): true barge-in by just talking is
  /// sacrificed — the user interrupts with Caps Lock / cancel instead, which
  /// still sends `response.cancel`. Because we never unmute mid-reply, the
  /// server's `input_audio_buffer.speech_started` can only ever be triggered
  /// by genuinely loud external audio, never by our own playback.
  void _handleMicBytes(Uint8List bytes) {
    if (!_running || _disposed || bytes.isEmpty) return;
    _lastFrameAt = _clock();
    if (!_gateMic) {
      client.sendAudio(resampler.convert(bytes));
      return;
    }
    // The gate is closed (the model is speaking). Decide whether the user is
    // talking over the reply or we are hearing our own speaker echo.
    final resampled = resampler.convert(bytes);
    if (_shouldForwardThroughGate(bytes)) {
      client.sendAudio(resampled);
      return;
    }
    // Gated: keep the wire alive with silence of the SAME sample count the mic
    // block would have produced, so timing stays real-time.
    client.sendAudio(Uint8List(resampled.lengthInBytes));
  }

  /// RMS of a PCM16 little-endian mono block, in int16 units.
  static double pcm16Rms(Uint8List pcm16) {
    final samples = pcm16.lengthInBytes ~/ 2;
    if (samples <= 0) return 0;
    final data = ByteData.sublistView(pcm16);
    var sumSquares = 0.0;
    for (var i = 0; i < samples; i++) {
      final value = data.getInt16(i * 2, Endian.little).toDouble();
      sumSquares += value * value;
    }
    return math.sqrt(sumSquares / samples);
  }

  /// Energy-gated barge-in decision for ONE mic frame while the gate is closed.
  ///
  /// 1. Measure the frame's RMS and fold it into the rolling echo floor, but
  ///    only while NOT latched: the user's own speech must never ratchet the
  ///    floor up behind them.
  /// 2. The trigger level is `max(absoluteMinRms, echoFloor * margin)`.
  /// 3. Loud frames must be SUSTAINED ([bargeInFrames] in a row) so a single
  ///    click or a plosive from the speaker cannot interrupt the reply.
  /// 4. Once triggered the decision LATCHES for the rest of the reply, so the
  ///    forwarded audio never flickers and the server's native VAD sees a
  ///    continuous user turn (it fires `speech_started` -> normal interruption).
  bool _shouldForwardThroughGate(Uint8List micBlock) {
    if (!bargeInEnabled) return false;
    // LATCHED: forward real audio and NEVER adapt the floor — the user's own
    // interruption speech must not ratchet the floor up behind them.
    if (_bargeInLatched) return true;
    final energy = pcm16Rms(micBlock);
    final threshold = math.max(
      bargeInAbsoluteMinRms,
      echoFloor * bargeInMargin,
    );
    if (energy > threshold) {
      // A speech candidate: it is ABOVE the trigger, so it is NOT echo. Fold
      // nothing into the floor — adapting from these frames would raise the
      // threshold on the first loud frame and a sustained utterance could
      // never accumulate the consecutive frames it needs to latch.
      _loudFrames++;
      if (_loudFrames >= bargeInFrames) {
        _bargeInLatched = true;
        _loudFrames = 0;
        return true;
      }
      return false;
    }
    // Below the trigger: this frame looks like speaker echo, so fold it into
    // the adaptive floor. It also breaks any loud streak (not sustained).
    _echoHistory.add(energy);
    while (_echoHistory.length > echoFloorHistoryFrames) {
      _echoHistory.removeAt(0);
    }
    _loudFrames = 0;
    return false;
  }

  /// Clears the barge-in latch and the echo-floor history at a reply boundary.
  void _resetBargeIn() {
    _bargeInLatched = false;
    _loudFrames = 0;
    _echoHistory.clear();
  }

  /// Enters the gate; called whenever reply audio starts arriving.
  void _closeMicGate() {
    _gateMic = true;
    _gateUntil = null;
  }

  /// Leaves the gate once nothing is streaming and playback drained + tail
  /// elapsed. A pending tail is re-checked by the keepalive tick.
  ///
  /// The barge-in latch and the echo floor are reset HERE, at the moment the
  /// microphone is actually handed back to the user — NOT on `response.done`.
  /// `response.done` can arrive while reply audio is still playing, and a
  /// barge-in during that tail must still work (resetting there would drop the
  /// latch mid-reply and expose the echo floor to a reset while audio plays).
  void _maybeOpenMicGate() {
    if (!_gateMic) return;
    if (_replyStreaming || _playbackDraining) {
      _gateUntil = null;
      return;
    }
    final until = _gateUntil ??= _clock().add(micGateTail);
    if (_clock().isBefore(until)) return;
    _gateMic = false;
    _gateUntil = null;
    _resetBargeIn();
  }

  void _handleReplyAudio(Uint8List chunk) {
    if (_disposed || _interrupted) return;
    _closeMicGate();
    _receivedAudioBytes += chunk.lengthInBytes;
    _pendingPlaybackList.addAll(chunk);
    unawaited(_flushPlaybackBuffer());
  }

  Future<void> _flushPlaybackBuffer({bool force = false}) async {
    if (_disposed) return;
    while (_pendingPlaybackList.length >= chunkBytes ||
        (force && _pendingPlaybackList.isNotEmpty)) {
      final take = _pendingPlaybackList.length >= chunkBytes
          ? chunkBytes
          : _pendingPlaybackList.length;
      final pcm = Uint8List.fromList(_pendingPlaybackList.sublist(0, take));
      _pendingPlaybackList.removeRange(0, take);
      final generation = _delegationGeneration;
      _playbackDraining = true;
      try {
        await playback.playPcm16(pcm, sampleRate: kMuseRealtimeSampleRate);
      } finally {
        _playbackDraining = false;
      }
      if (_disposed || generation != _delegationGeneration) return;
      _playedAudioBytes += pcm.lengthInBytes;
      onSpeechProgress?.call(speechProgress);
    }
    // Buffer drained: arm the ring-down tail, then unmute.
    _maybeOpenMicGate();
  }

  Future<void> _handleInterruption() async {
    _interrupted = true;
    _delegationGeneration++;
    _pendingPlaybackList.clear();
    _replyStreaming = false;
    _resetBargeIn();
    // A partial user turn is over; the next delta starts a fresh transcript.
    _userPartial = '';
    await playback.stop();
    // Playback is gone, but keep the gate closed for the ring-down tail.
    _maybeOpenMicGate();
    if (!_disposed) {
      _setPhase(VoicePhase.listening);
      onSpeechProgress?.call(0);
    }
  }

  Future<void> _handleDelegation(String delegationId) async {
    final request = _userPartial.trim();
    _setPhase(VoicePhase.thinking);
    String result;
    try {
      result = request.isEmpty
          ? 'No user transcript was available for this request.'
          : await onDelegation(request);
    } catch (error) {
      result = 'The request failed: ${error.runtimeType}';
    }
    if (_disposed) return;
    if (result.trim().isEmpty) {
      result = 'The request finished with no spoken answer.';
    }
    // Order matters: the delegation_output item first, then response.create so
    // the model speaks the result in its own words.
    client.sendDelegationOutput(delegationId: delegationId, text: result);
    client.sendResponseCreate();
    if (_phase == VoicePhase.thinking) _setPhase(VoicePhase.listening);
  }

  /// Sends an optional progress note the model can see without replying.
  void sendProgressNote(String text) {
    if (_disposed || text.trim().isEmpty) return;
    client.sendDeveloperInstruction(text);
  }

  /// Barge-in gesture: stops the current reply and drops its audio.
  Future<void> interrupt() async {
    client.sendCancel();
    await _handleInterruption();
  }

  /// Transparent auto-reconnect (fix 3).
  ///
  /// A server-initiated close, a socket error or an idle drop re-handshakes
  /// and resumes the session behind the user's back, with a bounded linear
  /// backoff. It NEVER runs when the teardown was user-initiated (Caps Lock
  /// cancel, toggle off, `stop()`) or when the server rejected the handshake
  /// (an auth failure cannot heal by retrying — that surfaces as a typed
  /// error). Note: the conversation CONTEXT resets across a reconnect (the
  /// protocol has no resume token); a fresh session starts with no history.
  void _scheduleReconnect() {
    if (_disposed || !_running || _userStopped || _handshakeRejected) return;
    if (_reconnectTimer?.isActive ?? false) return;
    if (_reconnectAttempts >= maxReconnectAttempts) {
      // Bounded: give up and surface the failure instead of spinning.
      _running = false;
      _setPhase(VoicePhase.error);
      onError?.call(
        'Muse Realtime Voice connection could not be restored after '
        '$_reconnectAttempts attempts.',
      );
      _stopKeepAlive();
      return;
    }
    final attempt = ++_reconnectAttempts;
    final delay = reconnectBaseDelay * attempt;
    _setPhase(VoicePhase.idle);
    _reconnectTimer = Timer(delay, () => unawaited(_runReconnect()));
  }

  Future<void> _runReconnect() async {
    _reconnectTimer = null;
    if (_disposed || !_running || _userStopped || _handshakeRejected) return;
    try {
      _closeMicGate();
      _replyStreaming = false;
      _playbackDraining = false;
      await client.connect(
        apiKey: _apiKey,
        instructions: _instructions,
        delegationInstructions: _delegationInstructions,
        voice: _voice,
        endpointingDelayMs: _endpointingDelayMs,
      );
      if (_disposed || _userStopped) {
        await client.close();
        return;
      }
      // Reconnected: resume the conversation at a clean turn boundary.
      _reconnectAttempts = 0;
      _gateMic = false;
      _gateUntil = null;
      _interrupted = false;
      _pendingPlaybackList.clear();
      _receivedAudioBytes = 0;
      _playedAudioBytes = 0;
      _lastFrameAt = _clock();
      _setPhase(VoicePhase.listening);
      _startKeepAlive();
    } on MuseRealtimeHandshakeException catch (error) {
      // Auth/param rejection: never retry, surface it.
      _handshakeRejected = true;
      _running = false;
      _setPhase(VoicePhase.error);
      onError?.call(error.message);
      _stopKeepAlive();
    } catch (_) {
      // Transport failure: another bounded attempt.
      _scheduleReconnect();
    }
  }

  void _stopKeepAlive() {
    _micWatchdog?.cancel();
    _micWatchdog = null;
  }

  void _cancelReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  Future<void> _cleanup() async {
    _stopKeepAlive();
    _cancelReconnect();
    final micSub = _micSub;
    _micSub = null;
    if (micSub != null) {
      try {
        await micSub.cancel();
      } catch (_) {}
    }
    try {
      await microphone.stop();
    } catch (_) {}
    await playback.stop();
  }

  Future<void> stop() async {
    // An explicit stop is user-initiated: never reconnect after it.
    _userStopped = true;
    if (!_running && _micSub == null) return;
    _running = false;
    _delegationGeneration++;
    await _cleanup();
    for (final sub in [
      _audioSub,
      _userDeltaSub,
      _userDoneSub,
      _assistantDeltaSub,
      _interruptionSub,
      _responseCreatedSub,
      _audioDoneSub,
      _responseDoneSub,
      _delegationSub,
      _errorSub,
      _connectionLostSub,
    ]) {
      try {
        await sub?.cancel();
      } catch (_) {}
    }
    _audioSub = null;
    _userDeltaSub = null;
    _userDoneSub = null;
    _assistantDeltaSub = null;
    _interruptionSub = null;
    _responseCreatedSub = null;
    _audioDoneSub = null;
    _responseDoneSub = null;
    _delegationSub = null;
    _errorSub = null;
    _connectionLostSub = null;
    _pendingPlaybackList.clear();
    _assistantTranscript.clear();
    _userPartial = '';
    await client.close();
    if (_phase != VoicePhase.error) _setPhase(VoicePhase.idle);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stop();
    await playback.dispose();
    await client.dispose();
  }
}

/// The self-extension directive appended to the realtime delegation
/// instructions: the listed capabilities are a starting point, never a limit.
const String kSelfExtensionDelegationNote =
    '\n## Self-Extension\n\n'
    'The list above is never a limit. When no listed tool fits the request, '
    'delegate it anyway: the backend can write a Python script with its file '
    'and terminal tools, run it, verify the output, iterate on failure, and '
    'report the real result. Persisted scripts live in tools/user_generated/ '
    'with a README index entry. Never say a capability is missing without '
    'first considering writing a script, and never fabricate results.\n';

/// Builds `session.delegation_instructions` in the documented shape:
/// a markdown list under `## Delegated Backend Capabilities`, one
/// `` - `tool`: description `` line per capability, followed by the
/// self-extension directive so the voice model never declines a task just
/// because the tool list has no matching entry.
String buildDelegationInstructions(Iterable<({String name, String description})> tools) {
  final buffer = StringBuffer('## Delegated Backend Capabilities\n\n');
  buffer.write('The backend can use these tools:\n');
  for (final tool in tools) {
    final description = tool.description.replaceAll('\n', ' ').trim();
    final bounded = description.length > 160
        ? '${description.substring(0, 157)}...'
        : description;
    buffer.write('- `${tool.name}`: $bounded\n');
  }
  buffer.write(kSelfExtensionDelegationNote);
  return buffer.toString();
}
